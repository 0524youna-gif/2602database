-- PostgreSQL 15+ schema for the cinema reservation project (final version).
-- Apply to a fresh database. Contains tables, constraints, indexes, triggers,
-- and the booking/cancellation functions. Application roles, authentication,
-- and payment processing are outside the current project scope.

BEGIN;

-- Required for EXCLUDE USING gist with an equality test on bigint (auditorium_id).
CREATE EXTENSION IF NOT EXISTS btree_gist;

-- ---------------------------------------------------------------------------
-- Tables
-- ---------------------------------------------------------------------------

CREATE TABLE users (
    user_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    email text NOT NULL UNIQUE,
    display_name text NOT NULL,
    role text NOT NULL DEFAULT 'CUSTOMER'
        CHECK (role IN ('CUSTOMER', 'ADMIN')),
    created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE movies (
    movie_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    title text NOT NULL,
    runtime_minutes integer NOT NULL CHECK (runtime_minutes > 0),
    release_date date,
    is_active boolean NOT NULL DEFAULT true,
    created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE genres (
    genre_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    genre_name text NOT NULL UNIQUE
);

CREATE TABLE movie_genres (
    movie_id bigint NOT NULL REFERENCES movies(movie_id) ON DELETE RESTRICT,
    genre_id bigint NOT NULL REFERENCES genres(genre_id) ON DELETE RESTRICT,
    PRIMARY KEY (movie_id, genre_id)
);

CREATE TABLE cinemas (
    cinema_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    cinema_name text NOT NULL,
    address text NOT NULL,
    is_active boolean NOT NULL DEFAULT true,
    created_at timestamptz NOT NULL DEFAULT now(),
    UNIQUE (cinema_name, address)
);

CREATE TABLE auditoriums (
    auditorium_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    cinema_id bigint NOT NULL REFERENCES cinemas(cinema_id) ON DELETE RESTRICT,
    auditorium_name text NOT NULL,
    is_active boolean NOT NULL DEFAULT true,
    UNIQUE (cinema_id, auditorium_name),
    UNIQUE (auditorium_id, cinema_id)
);

CREATE TABLE seats (
    seat_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    auditorium_id bigint NOT NULL REFERENCES auditoriums(auditorium_id) ON DELETE RESTRICT,
    seat_row text NOT NULL CHECK (length(trim(seat_row)) > 0),
    seat_number integer NOT NULL CHECK (seat_number > 0),
    seat_type text NOT NULL DEFAULT 'STANDARD'
        CHECK (seat_type IN ('STANDARD', 'PREMIUM', 'ACCESSIBLE')),
    is_active boolean NOT NULL DEFAULT true,
    UNIQUE (auditorium_id, seat_row, seat_number),
    -- Target of the composite FK from screening_seats (seat must belong to the auditorium).
    UNIQUE (auditorium_id, seat_id)
);

CREATE TABLE screenings (
    screening_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    movie_id bigint NOT NULL REFERENCES movies(movie_id) ON DELETE RESTRICT,
    auditorium_id bigint NOT NULL REFERENCES auditoriums(auditorium_id) ON DELETE RESTRICT,
    starts_at timestamptz NOT NULL,
    ends_at timestamptz NOT NULL,
    base_price numeric(10,2) NOT NULL CHECK (base_price >= 0),
    CHECK (ends_at > starts_at),
    -- Target of the composite FK from screening_seats.
    UNIQUE (screening_id, auditorium_id),
    -- Screenings in the same auditorium may not overlap. '[)' lets a screening
    -- start exactly when the previous one ends.
    CONSTRAINT ex_screenings_no_overlap EXCLUDE USING gist (
        auditorium_id WITH =,
        tstzrange(starts_at, ends_at, '[)') WITH &&
    )
);

CREATE TABLE screening_seats (
    screening_id bigint NOT NULL,
    -- Intentionally duplicated (derivable from screening_id) so that both
    -- composite FKs below can verify the screening and the seat share one auditorium.
    auditorium_id bigint NOT NULL,
    seat_id bigint NOT NULL,
    status text NOT NULL DEFAULT 'AVAILABLE'
        CHECK (status IN ('AVAILABLE', 'BLOCKED')),
    PRIMARY KEY (screening_id, seat_id),
    UNIQUE (screening_id, seat_id, auditorium_id),
    FOREIGN KEY (screening_id, auditorium_id)
        REFERENCES screenings(screening_id, auditorium_id) ON DELETE RESTRICT,
    FOREIGN KEY (auditorium_id, seat_id)
        REFERENCES seats(auditorium_id, seat_id) ON DELETE RESTRICT
);

CREATE TABLE reservations (
    reservation_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    user_id bigint NOT NULL REFERENCES users(user_id) ON DELETE RESTRICT,
    screening_id bigint NOT NULL REFERENCES screenings(screening_id) ON DELETE RESTRICT,
    status text NOT NULL DEFAULT 'CONFIRMED'
        CHECK (status IN ('CONFIRMED', 'CANCELLED')),
    created_at timestamptz NOT NULL DEFAULT now(),
    -- Target of the composite FK from reservation_seats.
    UNIQUE (reservation_id, screening_id)
);

CREATE TABLE reservation_seats (
    reservation_seat_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    reservation_id bigint NOT NULL,
    -- Intentionally duplicated so the header and the seat detail must point
    -- to the same screening (checked by the two composite FKs).
    screening_id bigint NOT NULL,
    seat_id bigint NOT NULL,
    status text NOT NULL DEFAULT 'BOOKED'
        CHECK (status IN ('BOOKED', 'CANCELLED')),
    -- Snapshot of the price at booking time.
    price_at_booking numeric(10,2) NOT NULL CHECK (price_at_booking >= 0),
    booked_at timestamptz NOT NULL DEFAULT now(),
    cancelled_at timestamptz,
    FOREIGN KEY (reservation_id, screening_id)
        REFERENCES reservations(reservation_id, screening_id) ON DELETE RESTRICT,
    FOREIGN KEY (screening_id, seat_id)
        REFERENCES screening_seats(screening_id, seat_id) ON DELETE RESTRICT,
    CHECK ((status = 'BOOKED' AND cancelled_at IS NULL)
        OR (status = 'CANCELLED' AND cancelled_at IS NOT NULL))
);

-- ---------------------------------------------------------------------------
-- Indexes
-- ---------------------------------------------------------------------------

-- At most one active booking can exist for a screening seat. Cancelled history remains.
CREATE UNIQUE INDEX uq_reservation_seats_active
    ON reservation_seats(screening_id, seat_id)
    WHERE status = 'BOOKED';

CREATE INDEX ix_screenings_movie_starts ON screenings(movie_id, starts_at);
CREATE INDEX ix_screenings_auditorium_starts ON screenings(auditorium_id, starts_at);
CREATE INDEX ix_reservations_user_created ON reservations(user_id, created_at DESC);

-- ---------------------------------------------------------------------------
-- Triggers: inactive resources cannot receive new screenings or screening seats
-- ---------------------------------------------------------------------------

CREATE FUNCTION validate_screening_resources_active()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF NOT EXISTS (
        SELECT 1
        FROM movies m
        JOIN auditoriums a ON a.auditorium_id = NEW.auditorium_id
        JOIN cinemas c ON c.cinema_id = a.cinema_id
        WHERE m.movie_id = NEW.movie_id
          AND m.is_active
          AND a.is_active
          AND c.is_active
    ) THEN
        RAISE EXCEPTION 'Movie, auditorium, or cinema is inactive';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_screenings_active_resources
BEFORE INSERT OR UPDATE OF movie_id, auditorium_id ON screenings
FOR EACH ROW
EXECUTE FUNCTION validate_screening_resources_active();

CREATE FUNCTION validate_screening_seat_active()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF NOT EXISTS (
        SELECT 1
        FROM screenings sc
        JOIN movies m ON m.movie_id = sc.movie_id
        JOIN auditoriums a ON a.auditorium_id = sc.auditorium_id
        JOIN cinemas c ON c.cinema_id = a.cinema_id
        JOIN seats s ON s.auditorium_id = NEW.auditorium_id
                    AND s.seat_id = NEW.seat_id
        WHERE sc.screening_id = NEW.screening_id
          AND sc.auditorium_id = NEW.auditorium_id
          AND m.is_active
          AND a.is_active
          AND c.is_active
          AND s.is_active
    ) THEN
        RAISE EXCEPTION 'Screening resources or seat are inactive or do not match';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_screening_seats_active_resources
BEFORE INSERT OR UPDATE OF screening_id, auditorium_id, seat_id ON screening_seats
FOR EACH ROW
EXECUTE FUNCTION validate_screening_seat_active();

-- ---------------------------------------------------------------------------
-- Atomic all-or-nothing booking
-- ---------------------------------------------------------------------------
-- Duplicate IDs, blocked/inactive/foreign seats, already-booked seats, or a
-- screening that has started raise an error; the call makes no partial reservation.
--
-- Concurrency (READ COMMITTED): step 1 locks the requested screening_seats rows
-- in seat_id order, so concurrent requests for the same seat run one after
-- another. Step 2 is a separate statement and therefore takes a new snapshot,
-- so a request that waited for the lock sees the other request's committed
-- booking and is rejected with a clear message. The partial unique index
-- uq_reservation_seats_active remains the final safeguard.
CREATE FUNCTION book_seats(
    p_user_id bigint,
    p_screening_id bigint,
    p_seat_ids bigint[]
) RETURNS bigint
LANGUAGE plpgsql
AS $$
DECLARE
    v_reservation_id bigint;
    v_locked_count integer;
BEGIN
    IF p_seat_ids IS NULL OR cardinality(p_seat_ids) = 0 THEN
        RAISE EXCEPTION 'At least one seat is required';
    END IF;

    IF cardinality(p_seat_ids) <> (
        SELECT count(DISTINCT ids.seat_id)
        FROM unnest(p_seat_ids) AS ids(seat_id)
    ) THEN
        RAISE EXCEPTION 'Duplicate seat IDs are not allowed';
    END IF;

    -- 1) Lock sellable seats of this screening in a stable order.
    PERFORM ss.seat_id
    FROM screening_seats ss
    JOIN seats s
      ON s.auditorium_id = ss.auditorium_id
     AND s.seat_id = ss.seat_id
    JOIN screenings sc ON sc.screening_id = ss.screening_id
    JOIN movies m ON m.movie_id = sc.movie_id
    JOIN auditoriums a ON a.auditorium_id = sc.auditorium_id
    JOIN cinemas c ON c.cinema_id = a.cinema_id
    WHERE ss.screening_id = p_screening_id
      AND ss.seat_id = ANY(p_seat_ids)
      AND ss.status = 'AVAILABLE'
      AND s.is_active
      AND m.is_active
      AND a.is_active
      AND c.is_active
      AND sc.starts_at > now()
    ORDER BY ss.seat_id
    FOR UPDATE OF ss;

    GET DIAGNOSTICS v_locked_count = ROW_COUNT;
    IF v_locked_count <> cardinality(p_seat_ids) THEN
        RAISE EXCEPTION 'One or more seats are unavailable, inactive, or do not belong to this screening';
    END IF;

    -- 2) Reject seats that already have an active booking.
    IF EXISTS (
        SELECT 1
        FROM reservation_seats rs
        WHERE rs.screening_id = p_screening_id
          AND rs.seat_id = ANY(p_seat_ids)
          AND rs.status = 'BOOKED'
    ) THEN
        RAISE EXCEPTION 'One or more seats are already booked';
    END IF;

    -- 3) Create the header and one detail row per seat.
    INSERT INTO reservations(user_id, screening_id)
    VALUES (p_user_id, p_screening_id)
    RETURNING reservation_id INTO v_reservation_id;

    INSERT INTO reservation_seats(reservation_id, screening_id, seat_id, price_at_booking)
    SELECT v_reservation_id, ss.screening_id, ss.seat_id, sc.base_price
    FROM screening_seats ss
    JOIN screenings sc ON sc.screening_id = ss.screening_id
    WHERE ss.screening_id = p_screening_id
      AND ss.seat_id = ANY(p_seat_ids)
      AND ss.status = 'AVAILABLE'
    ORDER BY ss.seat_id;

    RETURN v_reservation_id;
END;
$$;

-- ---------------------------------------------------------------------------
-- Partial or full cancellation, preserving history
-- ---------------------------------------------------------------------------
-- Only the owner may cancel, only before the screening starts, and every
-- selected seat must still be BOOKED; otherwise nothing is cancelled.
-- When no BOOKED seat remains, the reservation header becomes CANCELLED.
CREATE FUNCTION cancel_reservation_seats(
    p_user_id bigint,
    p_reservation_id bigint,
    p_reservation_seat_ids bigint[]
) RETURNS integer
LANGUAGE plpgsql
AS $$
DECLARE
    v_starts_at timestamptz;
    v_locked_count integer;
    v_cancelled_count integer;
BEGIN
    IF p_reservation_seat_ids IS NULL
       OR cardinality(p_reservation_seat_ids) = 0 THEN
        RAISE EXCEPTION 'At least one reservation seat is required';
    END IF;

    IF cardinality(p_reservation_seat_ids) <> (
        SELECT count(DISTINCT ids.reservation_seat_id)
        FROM unnest(p_reservation_seat_ids) AS ids(reservation_seat_id)
    ) THEN
        RAISE EXCEPTION 'Duplicate reservation seat IDs are not allowed';
    END IF;

    -- Lock the header first; checks ownership and state.
    SELECT sc.starts_at
    INTO v_starts_at
    FROM reservations r
    JOIN screenings sc ON sc.screening_id = r.screening_id
    WHERE r.reservation_id = p_reservation_id
      AND r.user_id = p_user_id
      AND r.status = 'CONFIRMED'
    FOR UPDATE OF r;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Reservation was not found, is not owned by this user, or is already cancelled';
    END IF;

    IF v_starts_at <= now() THEN
        RAISE EXCEPTION 'Cancellation is only allowed before the screening starts';
    END IF;

    PERFORM rs.reservation_seat_id
    FROM reservation_seats rs
    WHERE rs.reservation_id = p_reservation_id
      AND rs.reservation_seat_id = ANY(p_reservation_seat_ids)
      AND rs.status = 'BOOKED'
    ORDER BY rs.reservation_seat_id
    FOR UPDATE;

    GET DIAGNOSTICS v_locked_count = ROW_COUNT;
    IF v_locked_count <> cardinality(p_reservation_seat_ids) THEN
        RAISE EXCEPTION 'One or more selected seats are not active seats in this reservation';
    END IF;

    UPDATE reservation_seats
    SET status = 'CANCELLED',
        cancelled_at = now()
    WHERE reservation_id = p_reservation_id
      AND reservation_seat_id = ANY(p_reservation_seat_ids)
      AND status = 'BOOKED';

    GET DIAGNOSTICS v_cancelled_count = ROW_COUNT;
    IF v_cancelled_count <> cardinality(p_reservation_seat_ids) THEN
        RAISE EXCEPTION 'Cancellation did not update every selected seat';
    END IF;

    UPDATE reservations r
    SET status = 'CANCELLED'
    WHERE r.reservation_id = p_reservation_id
      AND NOT EXISTS (
          SELECT 1
          FROM reservation_seats rs
          WHERE rs.reservation_id = r.reservation_id
            AND rs.status = 'BOOKED'
      );

    RETURN v_cancelled_count;
END;
$$;

COMMIT;

-- Example calls (each call is atomic; on error nothing from that call is committed):
-- SELECT book_seats(1, 10, ARRAY[101, 102]::bigint[]);
-- SELECT cancel_reservation_seats(1, 5, ARRAY[7]::bigint[]);
