-- Одна такая схема на город. Каждый вызов функции / подготовленного запроса
-- ниже выполняется одной транзакцией на основном узле. Суммы храним в копейках, время в UTC.
CREATE TABLE city_zone (id integer PRIMARY KEY, area polygon NOT NULL);
CREATE TABLE driver (id uuid PRIMARY KEY, eligible_until timestamptz NOT NULL);
CREATE TABLE car (
    id uuid PRIMARY KEY, model text NOT NULL, rate integer NOT NULL CHECK (rate > 0),
    blocked boolean NOT NULL DEFAULT false, generation bigint NOT NULL DEFAULT 0
);
CREATE TABLE latest (
    car_id uuid PRIMARY KEY REFERENCES car, seq bigint NOT NULL, measured_at timestamptz NOT NULL,
    location point NOT NULL, energy smallint NOT NULL CHECK (energy BETWEEN 0 AND 100),
    locked boolean NOT NULL, parked boolean NOT NULL
);
CREATE INDEX latest_area ON latest USING gist (location);
CREATE TABLE booking (
    id uuid PRIMARY KEY, car_id uuid NOT NULL REFERENCES car, owner_id uuid NOT NULL REFERENCES driver,
    state text NOT NULL CHECK (state IN ('reserved','opening','active','closing','ended','cancelled','expired')),
    rate integer NOT NULL, expires_at timestamptz NOT NULL, started_at timestamptz, ended_at timestamptz,
    amount bigint CHECK (amount >= 0)
);
CREATE UNIQUE INDEX one_assignment ON booking (car_id)
    WHERE state IN ('reserved','opening','active','closing');
CREATE INDEX booking_history ON booking (owner_id, ended_at DESC, id DESC);
CREATE TABLE lock_command (
    id uuid PRIMARY KEY, booking_id uuid NOT NULL REFERENCES booking, kind text NOT NULL CHECK (kind IN ('open','close')),
    generation bigint NOT NULL, valid_until timestamptz NOT NULL,
    result text NOT NULL DEFAULT 'pending' CHECK (result IN ('pending','applied','rejected')), result_at timestamptz
);
CREATE UNIQUE INDEX one_pending_command ON lock_command (booking_id) WHERE result = 'pending';
-- Строка одновременно служит записью платежа и заданием для payment-worker.
CREATE TABLE payment (
    booking_id uuid PRIMARY KEY REFERENCES booking, amount bigint NOT NULL CHECK (amount >= 0),
    status text NOT NULL DEFAULT 'queued' CHECK (status IN ('queued','paid','declined','review')),
    due_at timestamptz NOT NULL DEFAULT now(), provider_ref text
);
CREATE INDEX due_payment ON payment (due_at, booking_id) WHERE status = 'queued';

-- 4a mapCars. Параметр $1 задаёт прямоугольник в координатах (долгота, широта).
PREPARE mapCars(box) AS
SELECT c.id, c.model, c.rate, l.location, l.energy, l.measured_at
FROM latest l JOIN car c ON c.id = l.car_id
WHERE l.location <@ $1 AND l.measured_at >= statement_timestamp() - interval '30 seconds'
  AND NOT c.blocked AND l.locked AND l.parked AND NOT EXISTS (
      SELECT 1 FROM booking b WHERE b.car_id = c.id AND
        (b.state IN ('opening','active','closing') OR (b.state = 'reserved' AND b.expires_at > statement_timestamp())))
ORDER BY c.id LIMIT 50;

-- 4b reserveCar. Клиент задаёт id брони. Перед любой сменой назначения берём одну
-- и ту же блокировку машины. Истёкшая бронь уже невидима на карте.
CREATE FUNCTION reserveCar(bid uuid, cid uuid, uid uuid) RETURNS booking LANGUAGE plpgsql AS $$
DECLARE v car; b booking;
BEGIN
    SELECT * INTO STRICT v FROM car WHERE id = cid FOR UPDATE;
    SELECT * INTO b FROM booking WHERE id = bid;
    IF FOUND THEN
        IF b.car_id <> cid OR b.owner_id <> uid THEN RAISE EXCEPTION 'key reused' USING ERRCODE='P0409'; END IF;
        IF b.state = 'reserved' AND b.expires_at <= clock_timestamp() THEN
            UPDATE booking SET state='expired' WHERE id=bid RETURNING * INTO b;
        END IF;
        RETURN b;
    END IF;
    IF NOT EXISTS (SELECT FROM driver WHERE id = uid AND eligible_until > clock_timestamp()) THEN
        RAISE EXCEPTION 'ineligible' USING ERRCODE='P0403';
    END IF;
    IF v.blocked OR NOT EXISTS (SELECT FROM latest WHERE car_id=cid AND locked AND parked
                      AND measured_at >= clock_timestamp() - interval '30 seconds') THEN
        RAISE EXCEPTION 'unavailable' USING ERRCODE='P0409';
    END IF;
    UPDATE booking SET state='expired' WHERE car_id=cid AND state='reserved' AND expires_at <= clock_timestamp();
    INSERT INTO booking(id,car_id,owner_id,state,rate,expires_at)
      VALUES(bid,cid,uid,'reserved',v.rate,clock_timestamp() + interval '10 minutes') RETURNING * INTO b;
    RETURN b;
END $$;

-- 4c / 4f prepareLock. Берём cid из брони, uid из удостоверения клиента.
CREATE FUNCTION prepareLock(bid uuid, uid uuid, action text, cmd uuid)
RETURNS TABLE(command lock_command, assignment booking, dispatch boolean) LANGUAGE plpgsql AS $$
DECLARE b booking; c lock_command; gen bigint;
BEGIN
    PERFORM 1 FROM car WHERE id=(SELECT car_id FROM booking WHERE id=bid) FOR UPDATE;
    SELECT * INTO STRICT b FROM booking WHERE id=bid AND owner_id=uid;
    SELECT * INTO c FROM lock_command WHERE id=cmd;
    IF FOUND THEN
        IF c.booking_id <> bid OR c.kind <> action THEN RAISE EXCEPTION 'key reused' USING ERRCODE='P0409'; END IF;
        RETURN QUERY SELECT c,b,false;
        RETURN;
    END IF;
    IF action='open' THEN
        IF b.state <> 'reserved' OR b.expires_at <= clock_timestamp()
           OR NOT EXISTS (SELECT FROM driver WHERE id=uid AND eligible_until > clock_timestamp())
           OR EXISTS (SELECT FROM car WHERE id=b.car_id AND blocked) THEN
            RAISE EXCEPTION 'cannot start' USING ERRCODE='P0409';
        END IF;
    ELSIF action='close' THEN
        IF b.state <> 'active' OR NOT EXISTS (SELECT FROM latest l WHERE l.car_id=b.car_id AND l.parked
            AND l.measured_at >= clock_timestamp() - interval '30 seconds'
            AND EXISTS (SELECT FROM city_zone z WHERE z.area @> l.location)) THEN
            RAISE EXCEPTION 'cannot end here' USING ERRCODE='P0409';
        END IF;
    ELSE RAISE EXCEPTION 'unknown action' USING ERRCODE='P0400';
    END IF;
    UPDATE car SET generation=generation+1 WHERE id=b.car_id RETURNING generation INTO gen;
    INSERT INTO lock_command(id,booking_id,kind,generation,valid_until)
      VALUES(cmd,bid,action,gen,clock_timestamp()+interval '8 seconds') RETURNING * INTO c;
    UPDATE booking SET state=CASE WHEN action='open' THEN 'opening' ELSE 'closing' END WHERE id=bid RETURNING * INTO b;
    RETURN QUERY SELECT c,b,true;
END $$;

-- 4d / 4g finishLock. Тот же переход вызывается из 4e при доставке квитанции в телеметрии.
CREATE FUNCTION finishLock(cid uuid, cmd uuid, outcome text, at_time timestamptz) RETURNS booking LANGUAGE plpgsql AS $$
DECLARE c lock_command; b booking; cost bigint;
BEGIN
    PERFORM 1 FROM car WHERE id=cid FOR UPDATE;
    SELECT k.* INTO STRICT c FROM lock_command k JOIN booking t ON t.id=k.booking_id WHERE k.id=cmd AND t.car_id=cid;
    SELECT * INTO STRICT b FROM booking WHERE id=c.booking_id;
    IF c.result <> 'pending' THEN
        IF c.result <> outcome OR c.result_at <> at_time THEN RAISE EXCEPTION 'receipt mismatch' USING ERRCODE='P0409'; END IF;
        RETURN b;
    END IF;
    IF outcome NOT IN ('applied','rejected') OR outcome IS NULL OR at_time IS NULL
       OR (outcome='applied' AND at_time > c.valid_until) THEN
        RAISE EXCEPTION 'bad receipt' USING ERRCODE='P0409';
    END IF;
    UPDATE lock_command SET result=outcome, result_at=at_time WHERE id=cmd;
    IF outcome='rejected' THEN
        UPDATE booking SET state=CASE WHEN c.kind='close' THEN 'active'
                              WHEN expires_at<=clock_timestamp() THEN 'expired' ELSE 'reserved' END WHERE id=b.id;
    ELSIF c.kind='open' THEN
        UPDATE booking SET state='active', started_at=at_time WHERE id=b.id;
    ELSE
        cost := b.rate::bigint * greatest(1, ceil(extract(epoch FROM at_time-b.started_at)/60)::bigint);
        UPDATE booking SET state='ended', ended_at=at_time, amount=cost WHERE id=b.id;
        INSERT INTO payment(booking_id,amount) VALUES(b.id,cost);
    END IF;
    SELECT * INTO b FROM booking WHERE id=b.id;
    RETURN b;
END $$;

-- 4e ingestSample. Устройство ведёт долговечный монотонный seq. Устаревший
-- пакет не затирает координаты, но может принести ранее не доставленную квитанцию.
-- Возвращённая команда нужна для сверки после потери синхронного ответа.
CREATE FUNCTION ingestSample(cid uuid, n bigint, ts timestamptz, pos point, fuel smallint,
    is_locked boolean, is_parked boolean, ack_id uuid, outcome text, ack_time timestamptz)
RETURNS lock_command LANGUAGE plpgsql AS $$
DECLARE pending lock_command;
BEGIN
    PERFORM 1 FROM car WHERE id=cid FOR UPDATE;
    IF ts > clock_timestamp() THEN RAISE EXCEPTION 'future sample' USING ERRCODE='P0400'; END IF;
    INSERT INTO latest VALUES(cid,n,ts,pos,fuel,is_locked,is_parked)
      ON CONFLICT(car_id) DO UPDATE SET seq=excluded.seq, measured_at=excluded.measured_at,
        location=excluded.location, energy=excluded.energy, locked=excluded.locked, parked=excluded.parked
        WHERE latest.seq < excluded.seq AND latest.measured_at <= excluded.measured_at;
    IF ack_id IS NOT NULL THEN PERFORM finishLock(cid,ack_id,outcome,ack_time); END IF;
    SELECT k.* INTO pending FROM lock_command k JOIN booking b ON b.id=k.booking_id
      WHERE b.car_id=cid AND b.state IN ('opening','closing') AND k.result='pending';
    RETURN pending;
END $$;

-- 4h cancelBooking. Повтор с тем же id не меняет состояние поездки.
CREATE FUNCTION cancelBooking(bid uuid, uid uuid) RETURNS booking LANGUAGE plpgsql AS $$
DECLARE b booking;
BEGIN
    PERFORM 1 FROM car WHERE id=(SELECT car_id FROM booking WHERE id=bid) FOR UPDATE;
    SELECT * INTO STRICT b FROM booking WHERE id=bid AND owner_id=uid;
    IF b.state='reserved' THEN
        UPDATE booking SET state=CASE WHEN expires_at<=clock_timestamp() THEN 'expired' ELSE 'cancelled' END
          WHERE id=bid RETURNING * INTO b;
    ELSIF b.state NOT IN ('cancelled','expired') THEN RAISE EXCEPTION 'already started' USING ERRCODE='P0409';
    END IF;
    RETURN b;
END $$;

-- 4i tripHistory, 4j fleetPage. Экран оператора передаёт в курсоре последний id машины.
PREPARE tripHistory(uuid,timestamptz,uuid) AS
SELECT b.id,b.car_id,b.started_at,b.ended_at,b.amount,p.status
  FROM booking b JOIN payment p ON p.booking_id=b.id
  WHERE b.owner_id=$1 AND b.state='ended' AND ($2 IS NULL OR (b.ended_at,b.id)<($2,$3))
  ORDER BY b.ended_at DESC,b.id DESC LIMIT 20;
PREPARE fleetPage(uuid) AS
SELECT c.id,c.blocked,l.location,l.measured_at,l.energy,l.locked,l.parked,b.id AS assignment_id,b.state
  FROM car c LEFT JOIN latest l ON l.car_id=c.id LEFT JOIN booking b ON b.car_id=c.id
   AND (b.state IN ('opening','active','closing') OR (b.state='reserved' AND b.expires_at>statement_timestamp()))
 WHERE ($1 IS NULL OR c.id > $1) ORDER BY c.id LIMIT 50;
-- 4k setBlocked. Повтор записывает то же конечное состояние.
PREPARE setBlocked(uuid,boolean) AS UPDATE car SET blocked=$2 WHERE id=$1 RETURNING id,blocked;

-- 6a claimPayments. Аренда задания на 10 секунд, до 32 строк за опрос города.
-- Один и тот же booking_id используется у провайдера и после истечения аренды.
PREPARE claimPayments AS
WITH batch AS (SELECT booking_id FROM payment WHERE status='queued' AND due_at<=statement_timestamp()
               ORDER BY due_at,booking_id LIMIT 32 FOR UPDATE SKIP LOCKED)
UPDATE payment p SET due_at=statement_timestamp()+interval '10 seconds' FROM batch JOIN booking b ON b.id=batch.booking_id
WHERE p.booking_id=batch.booking_id RETURNING p.booking_id,p.amount,b.owner_id;

-- 6b settlePayment. Провайдер гарантирует один итог для каждого ключа.
CREATE FUNCTION settlePayment(bid uuid, outcome text, ref text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE p payment;
BEGIN
    SELECT * INTO STRICT p FROM payment WHERE booking_id=bid FOR UPDATE;
    IF outcome NOT IN ('paid','declined','review') OR outcome IS NULL OR ref IS NULL THEN
        RAISE EXCEPTION 'invalid payment result' USING ERRCODE='P0400';
    END IF;
    IF p.status='queued' THEN
        UPDATE payment SET status=outcome, provider_ref=ref WHERE booking_id=bid;
    ELSIF p.status<>outcome OR p.provider_ref<>ref THEN
        RAISE EXCEPTION 'provider result mismatch' USING ERRCODE='P0409';
    END IF;
END $$;
