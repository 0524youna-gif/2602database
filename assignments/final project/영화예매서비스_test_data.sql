-- Test seed data for 영화예매서비스_schema.sql
-- Run once on a fresh database after the schema script succeeds.
-- Uses unique names and screening times to find generated IDs without assuming
-- that identity values start at 1.
--
-- All screening times are computed relative to the day the script runs
-- (Korea Standard Time), so booking and cancellation always work:
--   * base day = 2 days after today, KST
--   * 3 base screenings on the base day (demo / constraint checks)
--   * 27 daily screenings from base day + 1, alternating 강남/해운대
-- Result: screenings 30, screening_seats 240, reservations 30,
--         reservation_seats 31 (BOOKED 30, CANCELLED 1).

BEGIN;

-- Base day (00:00 KST, two days from now) used by every screening below.
CREATE TEMP TABLE seed_clock ON COMMIT DROP AS
SELECT (date_trunc('day', now() AT TIME ZONE 'Asia/Seoul') + interval '2 days')
       AT TIME ZONE 'Asia/Seoul' AS base_day;

INSERT INTO users (email, display_name, role) VALUES
    ('yuna.test@example.com', '윤아 테스트', 'CUSTOMER'),
    ('minjun.test@example.com', '민준 테스트', 'CUSTOMER'),
    ('admin.test@example.com', '관리자 테스트', 'ADMIN');

INSERT INTO movies (title, runtime_minutes, release_date) VALUES
    ('서울의 밤', 118, DATE '2026-11-20'),
    ('바다로 가는 길', 102, DATE '2026-11-21');

INSERT INTO genres (genre_name) VALUES
    ('드라마'), ('스릴러'), ('모험');

INSERT INTO movie_genres (movie_id, genre_id)
SELECT m.movie_id, g.genre_id
FROM (VALUES
    ('서울의 밤', '드라마'),
    ('서울의 밤', '스릴러'),
    ('바다로 가는 길', '드라마'),
    ('바다로 가는 길', '모험')
) AS x(movie_title, genre_name)
JOIN movies m ON m.title = x.movie_title
JOIN genres g ON g.genre_name = x.genre_name;

INSERT INTO cinemas (cinema_name, address) VALUES
    ('테스트 시네마 강남점', '서울특별시 강남구 테스트로 1'),
    ('테스트 시네마 해운대점', '부산광역시 해운대구 테스트로 2');

INSERT INTO auditoriums (cinema_id, auditorium_name)
SELECT c.cinema_id, '1관'
FROM cinemas c
WHERE c.cinema_name IN ('테스트 시네마 강남점', '테스트 시네마 해운대점');

-- Each auditorium has eight seats: A1-A4 (STANDARD) and B1-B4 (PREMIUM).
INSERT INTO seats (auditorium_id, seat_row, seat_number, seat_type)
SELECT a.auditorium_id,
       r.seat_row,
       n.seat_number,
       CASE WHEN r.seat_row = 'B' THEN 'PREMIUM' ELSE 'STANDARD' END
FROM auditoriums a
CROSS JOIN (VALUES ('A'), ('B')) AS r(seat_row)
CROSS JOIN generate_series(1, 4) AS n(seat_number)
WHERE a.auditorium_name = '1관';

-- 3 base screenings on the base day. ends_at = starts_at + runtime.
INSERT INTO screenings (movie_id, auditorium_id, starts_at, ends_at, base_price)
SELECT m.movie_id, a.auditorium_id,
       k.base_day + x.start_offset,
       k.base_day + x.start_offset + make_interval(mins => m.runtime_minutes),
       x.base_price
FROM (VALUES
    ('서울의 밤',      '테스트 시네마 강남점',   interval '14 hours',            14000::numeric),
    ('서울의 밤',      '테스트 시네마 강남점',   interval '18 hours',            14000::numeric),
    ('바다로 가는 길', '테스트 시네마 해운대점', interval '15 hours 30 minutes', 12000::numeric)
) AS x(movie_title, cinema_name, start_offset, base_price)
CROSS JOIN seed_clock k
JOIN movies m ON m.title = x.movie_title
JOIN cinemas c ON c.cinema_name = x.cinema_name
JOIN auditoriums a ON a.cinema_id = c.cinema_id AND a.auditorium_name = '1관';

-- 27 daily 14:00 screenings from base day + 1. Even days: 강남/서울의 밤,
-- odd days: 해운대/바다로 가는 길.
INSERT INTO screenings (movie_id, auditorium_id, starts_at, ends_at, base_price)
SELECT m.movie_id, a.auditorium_id,
       k.base_day + make_interval(days => d + 1, hours => 14),
       k.base_day + make_interval(days => d + 1, hours => 14, mins => m.runtime_minutes),
       12000
FROM generate_series(0, 26) AS d
CROSS JOIN seed_clock k
JOIN movies m
  ON m.title = CASE WHEN d % 2 = 0 THEN '서울의 밤' ELSE '바다로 가는 길' END
JOIN cinemas c
  ON c.cinema_name = CASE WHEN d % 2 = 0 THEN '테스트 시네마 강남점' ELSE '테스트 시네마 해운대점' END
JOIN auditoriums a ON a.cinema_id = c.cinema_id AND a.auditorium_name = '1관';

-- Make every physical seat available for each screening, except B4 at the
-- first base screening (14:00, 강남), which is blocked for constraint/query checks.
INSERT INTO screening_seats (screening_id, auditorium_id, seat_id, status)
SELECT sc.screening_id,
       sc.auditorium_id,
       s.seat_id,
       CASE WHEN sc.starts_at = k.base_day + interval '14 hours'
                  AND s.seat_row = 'B' AND s.seat_number = 4
            THEN 'BLOCKED'
            ELSE 'AVAILABLE'
       END
FROM screenings sc
CROSS JOIN seed_clock k
JOIN seats s ON s.auditorium_id = sc.auditorium_id;

-- Reservations on the base screenings (all through book_seats / cancel_reservation_seats).
DO $$
DECLARE
    v_base_day timestamptz;
    v_yuna bigint;
    v_minjun bigint;
    v_scr_1400 bigint;
    v_scr_busan bigint;
    v_seat_ids bigint[];
    v_seat_id bigint;
    v_reservation_id bigint;
    v_reservation_seat_id bigint;
BEGIN
    SELECT base_day INTO STRICT v_base_day FROM seed_clock;
    SELECT user_id INTO STRICT v_yuna FROM users WHERE email = 'yuna.test@example.com';
    SELECT user_id INTO STRICT v_minjun FROM users WHERE email = 'minjun.test@example.com';
    SELECT screening_id INTO STRICT v_scr_1400
    FROM screenings WHERE starts_at = v_base_day + interval '14 hours';
    SELECT screening_id INTO STRICT v_scr_busan
    FROM screenings WHERE starts_at = v_base_day + interval '15 hours 30 minutes';

    -- (1) 윤아 books A1 and A2 for the 14:00 screening: one reservation, two seats.
    SELECT array_agg(s.seat_id ORDER BY s.seat_number) INTO STRICT v_seat_ids
    FROM seats s
    JOIN screenings sc ON sc.auditorium_id = s.auditorium_id
    WHERE sc.screening_id = v_scr_1400
      AND s.seat_row = 'A' AND s.seat_number IN (1, 2);
    PERFORM book_seats(v_yuna, v_scr_1400, v_seat_ids);

    -- (2) 민준 books B1, cancels it (history kept), then books B1 again.
    --     Shows that the partial unique index allows rebooking after cancellation.
    SELECT s.seat_id INTO STRICT v_seat_id
    FROM seats s
    JOIN screenings sc ON sc.auditorium_id = s.auditorium_id
    WHERE sc.screening_id = v_scr_1400
      AND s.seat_row = 'B' AND s.seat_number = 1;

    v_reservation_id := book_seats(v_minjun, v_scr_1400, ARRAY[v_seat_id]);
    SELECT reservation_seat_id INTO STRICT v_reservation_seat_id
    FROM reservation_seats WHERE reservation_id = v_reservation_id;
    PERFORM cancel_reservation_seats(v_minjun, v_reservation_id, ARRAY[v_reservation_seat_id]);
    PERFORM book_seats(v_minjun, v_scr_1400, ARRAY[v_seat_id]);

    -- (3) 민준 books A1 for the Busan screening.
    SELECT s.seat_id INTO STRICT v_seat_id
    FROM seats s
    JOIN screenings sc ON sc.auditorium_id = s.auditorium_id
    WHERE sc.screening_id = v_scr_busan
      AND s.seat_row = 'A' AND s.seat_number = 1;
    PERFORM book_seats(v_minjun, v_scr_busan, ARRAY[v_seat_id]);
END;
$$;

-- 윤아 books seat A1 in each of the first 26 daily screenings (the last one stays empty).
DO $$
DECLARE
    v_base_day timestamptz;
    v_yuna bigint;
    r record;
BEGIN
    SELECT base_day INTO STRICT v_base_day FROM seed_clock;
    SELECT user_id INTO STRICT v_yuna FROM users WHERE email = 'yuna.test@example.com';

    FOR r IN
        SELECT sc.screening_id, s.seat_id
        FROM screenings sc
        JOIN seats s ON s.auditorium_id = sc.auditorium_id
                    AND s.seat_row = 'A' AND s.seat_number = 1
        WHERE sc.starts_at >= v_base_day + interval '1 day'
        ORDER BY sc.starts_at
        LIMIT 26
    LOOP
        PERFORM book_seats(v_yuna, r.screening_id, ARRAY[r.seat_id]);
    END LOOP;
END;
$$;

COMMIT;

-- Quick inspection after loading:
-- SELECT c.cinema_name, m.title, sc.starts_at, s.seat_row, s.seat_number, ss.status AS sale_status,
--        COALESCE(rs.status, 'AVAILABLE') AS reservation_status
-- FROM screenings sc
-- JOIN movies m USING (movie_id)
-- JOIN auditoriums a USING (auditorium_id)
-- JOIN cinemas c USING (cinema_id)
-- JOIN screening_seats ss USING (screening_id)
-- JOIN seats s USING (seat_id)
-- LEFT JOIN reservation_seats rs ON rs.screening_id = ss.screening_id
--                               AND rs.seat_id = ss.seat_id AND rs.status = 'BOOKED'
-- ORDER BY sc.starts_at, s.seat_row, s.seat_number;
--
-- Booking statistics per movie (expected: 서울의 밤 15건·16석, 바다로 가는 길 14건·14석):
-- SELECT m.title,
--        COUNT(DISTINCT r.reservation_id) AS confirmed_reservations,
--        COUNT(rs.reservation_seat_id)    AS booked_seats
-- FROM reservations r
-- JOIN screenings sc ON sc.screening_id = r.screening_id
-- JOIN movies m ON m.movie_id = sc.movie_id
-- JOIN reservation_seats rs ON rs.reservation_id = r.reservation_id AND rs.status = 'BOOKED'
-- WHERE r.status = 'CONFIRMED'
-- GROUP BY m.title
-- ORDER BY m.title;
--
-- These checks should return 0 rows and 1, respectively:
-- SELECT screening_id, seat_id, count(*)
-- FROM reservation_seats WHERE status = 'BOOKED'
-- GROUP BY screening_id, seat_id HAVING count(*) > 1;
-- SELECT count(*) AS preserved_cancelled_seat_history
-- FROM reservation_seats WHERE status = 'CANCELLED';
