-- 영화 예매 서비스 데이터 무결성·트랜잭션 검증 스크립트 (범용 버전)
-- 전제: 영화예매서비스_schema.sql이 먼저 적용되어 있어야 한다.
-- 이 스크립트는 샘플 데이터에 의존하지 않는다. 실행할 때마다 고유한
-- 임시 사용자/영화/극장/회차/좌석을 만들고 마지막에 ROLLBACK하여 제거한다.
-- 기존 업무 데이터는 수정하지 않는다.
--
-- 실행: 전체 파일을 한 번에 실행한다. 모든 검증 통과 시 DO 블록이 끝까지
-- 실행되고 마지막 ROLLBACK이 성공한다. 오류 발생 시 DBeaver에서 실행을
-- 중지한 뒤 같은 연결에서 ROLLBACK;을 실행하고 원인을 수정한 후 재실행한다.
-- 실제 두 세션 동시 예매는 이 단일 연결 스크립트가 검증하지 않는다.

BEGIN;

DO $$
DECLARE
    v_token text := replace(gen_random_uuid()::text, '-', '');
    v_user_id bigint;
    v_other_user_id bigint;
    v_movie_id bigint;
    v_genre_id bigint;
    v_cinema_id bigint;
    v_auditorium_id bigint;
    v_other_auditorium_id bigint;
    v_screening_id bigint;
    v_other_screening_id bigint;
    v_seat_a1 bigint;
    v_seat_a2 bigint;
    v_seat_a3 bigint;
    v_seat_a4 bigint;
    v_seat_b4 bigint;
    v_foreign_seat_id bigint;
    v_initial_reservation_id bigint;
    v_new_reservation_id bigint;
    v_missing_user_id bigint := -9223372036854775808;
    v_a1_reservation_seat_id bigint;
    v_a2_reservation_seat_id bigint;
    v_rebooked_seat_id bigint;
    v_before_count bigint;
    v_rejected boolean;
    v_starts_at timestamptz;
BEGIN
    -- 0) 고유한 테스트 fixture를 만든다. 기존 DB 내용/IDENTITY 값에 의존하지 않는다.
    INSERT INTO users(email, display_name, role)
    VALUES ('integrity-' || v_token || '@example.invalid', '무결성 테스트 사용자', 'CUSTOMER')
    RETURNING user_id INTO v_user_id;

    INSERT INTO users(email, display_name, role)
    VALUES ('integrity-other-' || v_token || '@example.invalid', '무결성 테스트 다른 사용자', 'CUSTOMER')
    RETURNING user_id INTO v_other_user_id;

    INSERT INTO movies(title, runtime_minutes, release_date)
    VALUES ('__integrity_test_movie_' || v_token, 100, CURRENT_DATE)
    RETURNING movie_id INTO v_movie_id;

    INSERT INTO genres(genre_name)
    VALUES ('__integrity_test_genre_' || v_token)
    RETURNING genre_id INTO v_genre_id;

    INSERT INTO movie_genres(movie_id, genre_id)
    VALUES (v_movie_id, v_genre_id);

    INSERT INTO cinemas(cinema_name, address)
    VALUES ('__integrity_test_cinema_' || v_token, '__integrity_test_address_' || v_token)
    RETURNING cinema_id INTO v_cinema_id;

    INSERT INTO auditoriums(cinema_id, auditorium_name)
    VALUES (v_cinema_id, '__integrity_test_auditorium_1_' || v_token)
    RETURNING auditorium_id INTO v_auditorium_id;

    INSERT INTO auditoriums(cinema_id, auditorium_name)
    VALUES (v_cinema_id, '__integrity_test_auditorium_2_' || v_token)
    RETURNING auditorium_id INTO v_other_auditorium_id;

    INSERT INTO seats(auditorium_id, seat_row, seat_number, seat_type) VALUES
        (v_auditorium_id, 'A', 1, 'STANDARD'),
        (v_auditorium_id, 'A', 2, 'STANDARD'),
        (v_auditorium_id, 'A', 3, 'STANDARD'),
        (v_auditorium_id, 'A', 4, 'STANDARD'),
        (v_auditorium_id, 'B', 4, 'STANDARD'),
        (v_other_auditorium_id, 'A', 1, 'STANDARD');

    SELECT seat_id INTO STRICT v_seat_a1 FROM seats
    WHERE auditorium_id = v_auditorium_id AND seat_row = 'A' AND seat_number = 1;
    SELECT seat_id INTO STRICT v_seat_a2 FROM seats
    WHERE auditorium_id = v_auditorium_id AND seat_row = 'A' AND seat_number = 2;
    SELECT seat_id INTO STRICT v_seat_a3 FROM seats
    WHERE auditorium_id = v_auditorium_id AND seat_row = 'A' AND seat_number = 3;
    SELECT seat_id INTO STRICT v_seat_a4 FROM seats
    WHERE auditorium_id = v_auditorium_id AND seat_row = 'A' AND seat_number = 4;
    SELECT seat_id INTO STRICT v_seat_b4 FROM seats
    WHERE auditorium_id = v_auditorium_id AND seat_row = 'B' AND seat_number = 4;
    SELECT seat_id INTO STRICT v_foreign_seat_id FROM seats
    WHERE auditorium_id = v_other_auditorium_id AND seat_row = 'A' AND seat_number = 1;

    v_starts_at := date_trunc('minute', now() + interval '2 days');

    INSERT INTO screenings(movie_id, auditorium_id, starts_at, ends_at, base_price)
    VALUES (v_movie_id, v_auditorium_id, v_starts_at, v_starts_at + interval '100 minutes', 12000)
    RETURNING screening_id INTO v_screening_id;

    INSERT INTO screenings(movie_id, auditorium_id, starts_at, ends_at, base_price)
    VALUES (v_movie_id, v_other_auditorium_id, v_starts_at, v_starts_at + interval '100 minutes', 12000)
    RETURNING screening_id INTO v_other_screening_id;

    INSERT INTO screening_seats(screening_id, auditorium_id, seat_id, status)
    SELECT v_screening_id, v_auditorium_id, s.seat_id,
           CASE WHEN s.seat_id = v_seat_b4 THEN 'BLOCKED' ELSE 'AVAILABLE' END
    FROM seats s
    WHERE s.auditorium_id = v_auditorium_id;

    INSERT INTO screening_seats(screening_id, auditorium_id, seat_id, status)
    VALUES (v_other_screening_id, v_other_auditorium_id, v_foreign_seat_id, 'AVAILABLE');

    -- 시작 좌석 2개를 예매해 중복 예매·부분 취소의 기준 데이터로 사용한다.
    v_initial_reservation_id := book_seats(v_user_id, v_screening_id, ARRAY[v_seat_a1, v_seat_a2]);

    -- 1) 복합 PK: 이미 연결된 영화-장르 쌍은 두 번 저장할 수 없다.
    v_rejected := false;
    BEGIN
        INSERT INTO movie_genres(movie_id, genre_id) VALUES (v_movie_id, v_genre_id);
    EXCEPTION WHEN unique_violation THEN
        v_rejected := true;
    END;
    IF NOT v_rejected THEN
        RAISE EXCEPTION 'PK 검증 실패: 중복 영화-장르 조합이 거절되지 않았습니다.';
    END IF;

    -- 2) FK: 존재하지 않는 사용자를 참조하는 예매를 거절한다.
    WHILE EXISTS (SELECT 1 FROM users WHERE user_id = v_missing_user_id) LOOP
        v_missing_user_id := v_missing_user_id + 1;
    END LOOP;
    v_rejected := false;
    BEGIN
        INSERT INTO reservations(user_id, screening_id)
        VALUES (v_missing_user_id, v_screening_id);
    EXCEPTION WHEN foreign_key_violation THEN
        v_rejected := true;
    END;
    IF NOT v_rejected THEN
        RAISE EXCEPTION 'FK 검증 실패: 존재하지 않는 사용자를 참조한 예매가 거절되지 않았습니다.';
    END IF;

    -- 3) CHECK: 지원하지 않는 회차 좌석 상태를 거절한다.
    v_rejected := false;
    BEGIN
        UPDATE screening_seats SET status = 'SOLD'
        WHERE screening_id = v_screening_id AND seat_id = v_seat_a3;
    EXCEPTION WHEN check_violation THEN
        v_rejected := true;
    END;
    IF NOT v_rejected THEN
        RAISE EXCEPTION 'CHECK 검증 실패: 허용되지 않은 좌석 상태가 거절되지 않았습니다.';
    END IF;

    -- 4) 좌석-상영관 소속 검사: 다른 상영관 좌석을 이 회차에 붙이지 못한다.
    -- 트리거가 먼저 거절할 수 있으므로 trigger exception 또는 FK 위반을 모두 허용한다.
    v_rejected := false;
    BEGIN
        INSERT INTO screening_seats(screening_id, auditorium_id, seat_id, status)
        VALUES (v_screening_id, v_auditorium_id, v_foreign_seat_id, 'AVAILABLE');
    EXCEPTION WHEN raise_exception OR foreign_key_violation THEN
        v_rejected := true;
    END;
    IF NOT v_rejected THEN
        RAISE EXCEPTION '좌석 소속 검증 실패: 다른 상영관 좌석이 회차에 연결되었습니다.';
    END IF;

    -- 5) 부분 UNIQUE 인덱스: 활성 예매가 있는 좌석에 두 번째 BOOKED 행을 막는다.
    v_rejected := false;
    BEGIN
        INSERT INTO reservations(user_id, screening_id)
        VALUES (v_user_id, v_screening_id)
        RETURNING reservation_id INTO v_new_reservation_id;

        INSERT INTO reservation_seats(
            reservation_id, screening_id, seat_id, status, price_at_booking
        ) VALUES (
            v_new_reservation_id, v_screening_id, v_seat_a1, 'BOOKED', 12000
        );
    EXCEPTION WHEN unique_violation THEN
        v_rejected := true;
    END;
    IF NOT v_rejected THEN
        RAISE EXCEPTION 'UNIQUE 검증 실패: 한 회차 좌석의 중복 활성 예매가 허용되었습니다.';
    END IF;

    -- 6) 정상 예매: 헤더와 좌석 상세가 함께 만들어진다.
    v_new_reservation_id := book_seats(v_user_id, v_screening_id, ARRAY[v_seat_a3]);
    IF NOT EXISTS (
        SELECT 1 FROM reservations
        WHERE reservation_id = v_new_reservation_id
          AND user_id = v_user_id AND screening_id = v_screening_id AND status = 'CONFIRMED'
    ) OR NOT EXISTS (
        SELECT 1 FROM reservation_seats
        WHERE reservation_id = v_new_reservation_id
          AND screening_id = v_screening_id
          AND seat_id = v_seat_a3 AND status = 'BOOKED'
    ) THEN
        RAISE EXCEPTION '정상 예매 검증 실패: 예약 헤더와 좌석 상세가 함께 생성되지 않았습니다.';
    END IF;

    -- 7) 이미 예매된 좌석은 거절되고, 함수가 만든 예약 헤더도 남지 않는다.
    SELECT count(*) INTO v_before_count FROM reservations WHERE user_id = v_user_id;
    v_rejected := false;
    BEGIN
        PERFORM book_seats(v_user_id, v_screening_id, ARRAY[v_seat_a1]);
    EXCEPTION WHEN unique_violation OR raise_exception THEN
        v_rejected := true;
    END;
    IF NOT v_rejected OR (SELECT count(*) FROM reservations WHERE user_id = v_user_id) <> v_before_count THEN
        RAISE EXCEPTION '중복 예매 검증 실패: 요청이 거절되지 않았거나 예약 헤더가 남았습니다.';
    END IF;

    -- BLOCKED 좌석은 예매 함수에서 거절한다.
    v_rejected := false;
    BEGIN
        PERFORM book_seats(v_user_id, v_screening_id, ARRAY[v_seat_b4]);
    EXCEPTION WHEN raise_exception THEN
        v_rejected := true;
    END;
    IF NOT v_rejected THEN
        RAISE EXCEPTION 'BLOCKED 검증 실패: 판매 차단 좌석이 예매되었습니다.';
    END IF;

    -- 8) 여러 좌석 중 하나라도 불가하면 전체 요청이 실패하고 빈 좌석도 예약되지 않는다.
    SELECT count(*) INTO v_before_count FROM reservations WHERE user_id = v_user_id;
    v_rejected := false;
    BEGIN
        PERFORM book_seats(v_user_id, v_screening_id, ARRAY[v_seat_a1, v_seat_a4]);
    EXCEPTION WHEN unique_violation OR raise_exception THEN
        v_rejected := true;
    END;
    IF NOT v_rejected
       OR EXISTS (SELECT 1 FROM reservation_seats
                  WHERE screening_id = v_screening_id AND seat_id = v_seat_a4 AND status = 'BOOKED')
       OR (SELECT count(*) FROM reservations WHERE user_id = v_user_id) <> v_before_count THEN
        RAISE EXCEPTION '원자성 검증 실패: 부분 예매가 남거나 예약 헤더가 생성되었습니다.';
    END IF;

    -- 중복 좌석 ID 입력은 거절한다.
    v_rejected := false;
    BEGIN
        PERFORM book_seats(v_user_id, v_screening_id, ARRAY[v_seat_a4, v_seat_a4]);
    EXCEPTION WHEN raise_exception THEN
        v_rejected := true;
    END;
    IF NOT v_rejected THEN
        RAISE EXCEPTION '입력 검증 실패: 요청 배열의 중복 좌석 ID가 거절되지 않았습니다.';
    END IF;

    -- 9) 함수 실행 후 트랜잭션 내부 오류가 나면 함수 변경분도 되돌아간다.
    BEGIN
        PERFORM book_seats(v_user_id, v_screening_id, ARRAY[v_seat_a4]);
        RAISE EXCEPTION USING ERRCODE = 'ZX001', MESSAGE = '테스트용 강제 롤백';
    EXCEPTION WHEN SQLSTATE 'ZX001' THEN
        NULL;
    END;
    IF EXISTS (SELECT 1 FROM reservation_seats
               WHERE screening_id = v_screening_id AND seat_id = v_seat_a4 AND status = 'BOOKED') THEN
        RAISE EXCEPTION 'ROLLBACK 검증 실패: 강제 롤백한 좌석 예매가 남았습니다.';
    END IF;

    -- 10) 부분 취소: A1만 취소하면 A2와 예약 헤더는 계속 CONFIRMED다.
    SELECT reservation_seat_id INTO STRICT v_a1_reservation_seat_id
    FROM reservation_seats
    WHERE reservation_id = v_initial_reservation_id AND seat_id = v_seat_a1 AND status = 'BOOKED';
    SELECT reservation_seat_id INTO STRICT v_a2_reservation_seat_id
    FROM reservation_seats
    WHERE reservation_id = v_initial_reservation_id AND seat_id = v_seat_a2 AND status = 'BOOKED';

    PERFORM cancel_reservation_seats(v_user_id, v_initial_reservation_id, ARRAY[v_a1_reservation_seat_id]);
    IF NOT EXISTS (SELECT 1 FROM reservation_seats
                   WHERE reservation_seat_id = v_a1_reservation_seat_id
                     AND status = 'CANCELLED' AND cancelled_at IS NOT NULL)
       OR NOT EXISTS (SELECT 1 FROM reservation_seats
                      WHERE reservation_seat_id = v_a2_reservation_seat_id AND status = 'BOOKED')
       OR NOT EXISTS (SELECT 1 FROM reservations
                      WHERE reservation_id = v_initial_reservation_id AND status = 'CONFIRMED') THEN
        RAISE EXCEPTION '부분 취소 검증 실패: 남은 좌석 또는 예약 헤더 상태가 올바르지 않습니다.';
    END IF;

    -- 다른 사용자는 해당 예약의 좌석을 취소할 수 없다.
    v_rejected := false;
    BEGIN
        PERFORM cancel_reservation_seats(v_other_user_id, v_initial_reservation_id, ARRAY[v_a2_reservation_seat_id]);
    EXCEPTION WHEN raise_exception THEN
        v_rejected := true;
    END;
    IF NOT v_rejected THEN
        RAISE EXCEPTION '소유자 검증 실패: 다른 사용자의 예약 취소가 허용되었습니다.';
    END IF;

    -- 마지막 BOOKED 좌석을 취소하면 헤더가 CANCELLED로 바뀐다.
    PERFORM cancel_reservation_seats(v_user_id, v_initial_reservation_id, ARRAY[v_a2_reservation_seat_id]);
    IF NOT EXISTS (SELECT 1 FROM reservations
                   WHERE reservation_id = v_initial_reservation_id AND status = 'CANCELLED')
       OR (SELECT count(*) FROM reservation_seats
           WHERE reservation_id = v_initial_reservation_id AND status = 'BOOKED') <> 0 THEN
        RAISE EXCEPTION '전체 취소 검증 실패: 모든 좌석 취소 후 예약 헤더가 취소되지 않았습니다.';
    END IF;

    -- 취소된 좌석의 이력은 남고, 같은 좌석은 새 예약으로 다시 예매할 수 있다.
    v_new_reservation_id := book_seats(v_user_id, v_screening_id, ARRAY[v_seat_a1]);
    IF NOT EXISTS (SELECT 1 FROM reservation_seats
                   WHERE reservation_id = v_initial_reservation_id
                     AND seat_id = v_seat_a1 AND status = 'CANCELLED')
       OR NOT EXISTS (SELECT 1 FROM reservation_seats
                      WHERE reservation_id = v_new_reservation_id
                        AND seat_id = v_seat_a1 AND status = 'BOOKED') THEN
        RAISE EXCEPTION '취소 이력/재예매 검증 실패: 이전 이력 또는 새 예약이 없습니다.';
    END IF;

    -- 11) 회차 시간 중복은 같은 상영관에서 거절되고, 다른 상영관 회차는 허용된다.
    v_rejected := false;
    BEGIN
        INSERT INTO screenings(movie_id, auditorium_id, starts_at, ends_at, base_price)
        VALUES (v_movie_id, v_auditorium_id,
                v_starts_at + interval '30 minutes', v_starts_at + interval '90 minutes', 12000);
    EXCEPTION WHEN exclusion_violation THEN
        v_rejected := true;
    END;
    IF NOT v_rejected THEN
        RAISE EXCEPTION '회차 중복 검증 실패: 같은 상영관의 겹치는 시간이 저장되었습니다.';
    END IF;

    -- 12) 상영 시작 전까지만 취소 가능하다.
    SELECT reservation_seat_id INTO STRICT v_rebooked_seat_id
    FROM reservation_seats
    WHERE reservation_id = v_new_reservation_id AND seat_id = v_seat_a1 AND status = 'BOOKED';
    UPDATE screenings
    SET starts_at = now() - interval '1 hour', ends_at = now() + interval '39 minutes'
    WHERE screening_id = v_screening_id;

    v_rejected := false;
    BEGIN
        PERFORM cancel_reservation_seats(v_user_id, v_new_reservation_id, ARRAY[v_rebooked_seat_id]);
    EXCEPTION WHEN raise_exception THEN
        v_rejected := true;
    END;
    IF NOT v_rejected OR NOT EXISTS (
        SELECT 1 FROM reservation_seats
        WHERE reservation_seat_id = v_rebooked_seat_id AND status = 'BOOKED'
    ) THEN
        RAISE EXCEPTION '취소 마감 검증 실패: 시작한 회차의 취소가 허용되었거나 좌석이 변경되었습니다.';
    END IF;

    RAISE NOTICE '모든 범용 무결성·예매·부분 취소 검증을 통과했습니다.';
END;
$$;

-- 테스트 fixture와 모든 테스트 변경을 제거한다.
ROLLBACK;


