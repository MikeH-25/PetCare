-- =====================================================================
-- PetCare · V1__init_schema.sql  (Flyway migration, PostgreSQL 14+)
-- Σχήμα πρώτης μορφής (v0.1).
-- =====================================================================

-- Απαραίτητο για exclusion constraints που συνδυάζουν ισότητα (=) σε
-- bigint με επικάλυψη (&&) σε ranges. Περιλαμβάνεται στο contrib του
-- επίσημου postgres image.
CREATE EXTENSION IF NOT EXISTS btree_gist;

-- ---------------------------------------------------------------------
-- 1. USERS: ιδιοκτήτες, κτηνίατροι, (προαιρετικά) admin
-- ---------------------------------------------------------------------
CREATE TABLE users (
    id             BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    email          VARCHAR(255) NOT NULL,
    password_hash  VARCHAR(255) NOT NULL,          -- ποτέ plaintext (BCrypt)
    full_name      VARCHAR(150) NOT NULL,
    role           VARCHAR(10)  NOT NULL,
    created_at     TIMESTAMPTZ  NOT NULL DEFAULT now(),
    CONSTRAINT uq_users_email UNIQUE (email),
    CONSTRAINT ck_users_role  CHECK (role IN ('OWNER', 'VET', 'ADMIN'))
);

-- ---------------------------------------------------------------------
-- 2. PETS: κάθε κατοικίδιο ανήκει σε έναν ιδιοκτήτη (N:1)
-- ---------------------------------------------------------------------
CREATE TABLE pets (
    id                BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    owner_id          BIGINT       NOT NULL REFERENCES users(id),
    name              VARCHAR(100) NOT NULL,
    species           VARCHAR(20)  NOT NULL,
    breed             VARCHAR(100),
    birth_date        DATE,
    microchip_number  VARCHAR(30),                  -- προαιρετικό, αλλά μοναδικό όταν υπάρχει
    created_at        TIMESTAMPTZ  NOT NULL DEFAULT now(),
    CONSTRAINT ck_pets_species CHECK (species IN ('DOG', 'CAT', 'BIRD', 'RABBIT', 'OTHER')),
    CONSTRAINT ck_pets_birth   CHECK (birth_date IS NULL OR birth_date <= CURRENT_DATE)
);

-- Μοναδικότητα microchip (τα NULL δεν συγκρούονται)
CREATE UNIQUE INDEX uq_pets_microchip
    ON pets (microchip_number) WHERE microchip_number IS NOT NULL;

-- Ίδιος ιδιοκτήτης δεν μπορεί να έχει δύο κατοικίδια με το ίδιο όνομα
CREATE UNIQUE INDEX uq_pets_owner_name
    ON pets (owner_id, lower(name));

CREATE INDEX ix_pets_owner ON pets (owner_id);

-- ---------------------------------------------------------------------
-- 3. VET_AVAILABILITY: εβδομαδιαίο ωράριο κτηνιάτρου
-- ---------------------------------------------------------------------
CREATE TABLE vet_availability (
    id           BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    vet_id       BIGINT   NOT NULL REFERENCES users(id),
    day_of_week  SMALLINT NOT NULL,                 -- 1 = Δευτέρα ... 7 = Κυριακή (ISO)
    start_time   TIME     NOT NULL,
    end_time     TIME     NOT NULL,
    CONSTRAINT ck_avail_day   CHECK (day_of_week BETWEEN 1 AND 7),
    CONSTRAINT ck_avail_times CHECK (end_time > start_time),
    -- Δύο ωράρια του ίδιου κτηνιάτρου την ίδια μέρα δεν επικαλύπτονται
    CONSTRAINT ex_avail_no_overlap EXCLUDE USING gist (
        vet_id      WITH =,
        day_of_week WITH =,
        -- δεν υπάρχει built-in timerange: χρησιμοποιούμε tsrange πάνω σε σταθερή ημερομηνία
        tsrange(DATE '2000-01-01' + start_time, DATE '2000-01-01' + end_time) WITH &&
    )
);

-- ---------------------------------------------------------------------
-- 4. APPOINTMENTS: ραντεβού (pet + vet + χρονικό διάστημα)
-- ---------------------------------------------------------------------
CREATE TABLE appointments (
    id          BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    pet_id      BIGINT       NOT NULL REFERENCES pets(id),
    vet_id      BIGINT       NOT NULL REFERENCES users(id),
    starts_at   TIMESTAMPTZ  NOT NULL,
    ends_at     TIMESTAMPTZ  NOT NULL,
    type        VARCHAR(20)  NOT NULL DEFAULT 'CHECKUP',
    status      VARCHAR(12)  NOT NULL DEFAULT 'PENDING',
    reason      VARCHAR(500),
    created_at  TIMESTAMPTZ  NOT NULL DEFAULT now(),
    version     BIGINT       NOT NULL DEFAULT 0,    -- για @Version (optimistic locking)
    CONSTRAINT ck_appt_time   CHECK (ends_at > starts_at),
    CONSTRAINT ck_appt_type   CHECK (type   IN ('CHECKUP', 'VACCINATION', 'TREATMENT', 'SURGERY')),
    CONSTRAINT ck_appt_status CHECK (status IN ('PENDING', 'CONFIRMED', 'CANCELLED', 'COMPLETED')),

    -- ΚΑΝΟΝΑΣ: ο ίδιος κτηνίατρος δεν έχει δύο ενεργά ραντεβού που επικαλύπτονται.
    -- Εφαρμόζεται από τη ΒΔ, άρα ισχύει και υπό ταυτόχρονα αιτήματα.
    -- Τα ακυρωμένα ραντεβού αποδεσμεύουν την ώρα.
    CONSTRAINT ex_appt_vet_no_overlap EXCLUDE USING gist (
        vet_id WITH =,
        tstzrange(starts_at, ends_at) WITH &&
    ) WHERE (status <> 'CANCELLED'),

    -- Το ίδιο κατοικίδιο δεν μπορεί να είναι σε δύο ραντεβού ταυτόχρονα
    CONSTRAINT ex_appt_pet_no_overlap EXCLUDE USING gist (
        pet_id WITH =,
        tstzrange(starts_at, ends_at) WITH &&
    ) WHERE (status <> 'CANCELLED')
);

CREATE INDEX ix_appt_pet ON appointments (pet_id);
CREATE INDEX ix_appt_vet ON appointments (vet_id, starts_at);

-- ---------------------------------------------------------------------
-- 5. VISIT_RECORDS: σημειώσεις/θεραπεία μιας επίσκεψης (1:1 με appointment)
-- ---------------------------------------------------------------------
CREATE TABLE visit_records (
    id             BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    appointment_id BIGINT      NOT NULL REFERENCES appointments(id),
    diagnosis      TEXT,
    notes          TEXT,
    treatment      TEXT,
    created_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT uq_visit_appointment UNIQUE (appointment_id)
);

-- ---------------------------------------------------------------------
-- 6. VACCINE_TYPES: κατάλογος εμβολίων με ελάχιστο διάστημα επανάληψης
-- ---------------------------------------------------------------------
CREATE TABLE vaccine_types (
    id                 BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    code               VARCHAR(30)  NOT NULL,
    name               VARCHAR(100) NOT NULL,
    min_interval_days  INTEGER      NOT NULL,
    CONSTRAINT uq_vaccine_code UNIQUE (code),
    CONSTRAINT ck_vaccine_interval CHECK (min_interval_days > 0)
);

INSERT INTO vaccine_types (code, name, min_interval_days) VALUES
    ('RABIES',        'Λύσσα',                 365),
    ('DHPP',          'Πολυδύναμο σκύλου',     365),
    ('FVRCP',         'Πολυδύναμο γάτας',      365),
    ('LEPTOSPIROSIS', 'Λεπτοσπείρωση',         180);

-- ---------------------------------------------------------------------
-- 7. VACCINATIONS: εμβολιασμοί (+ κατάσταση δήλωσης στο εξωτερικό Registry)
-- ---------------------------------------------------------------------
CREATE TABLE vaccinations (
    id                  BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    pet_id              BIGINT      NOT NULL REFERENCES pets(id),
    vaccine_type_id     BIGINT      NOT NULL REFERENCES vaccine_types(id),
    visit_record_id     BIGINT      REFERENCES visit_records(id),
    administered_on     DATE        NOT NULL,
    -- Αντίγραφο του min_interval_days τη στιγμή του εμβολιασμού· χρειάζεται
    -- ώστε το constraint παρακάτω να ορίζεται μέσα στον ίδιο πίνακα.
    min_interval_days   INTEGER     NOT NULL,
    next_due_on         DATE GENERATED ALWAYS AS (administered_on + min_interval_days) STORED,

    -- Κατάσταση δήλωσης στο εξωτερικό Registry. UNKNOWN = το POST έγινε αλλά
    -- δεν ξέρουμε το αποτέλεσμα (timeout / χαμένη απάντηση).
    registry_status     VARCHAR(12) NOT NULL DEFAULT 'PENDING',
    registry_reference  VARCHAR(100),
    -- Idempotency key που στέλνεται στο εξωτερικό POST (επέκταση Α2)
    registry_request_id UUID        NOT NULL DEFAULT gen_random_uuid(),

    created_at          TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT uq_vacc_request_id UNIQUE (registry_request_id),
    CONSTRAINT ck_vacc_interval   CHECK (min_interval_days > 0),
    CONSTRAINT ck_vacc_registry   CHECK (registry_status IN ('PENDING', 'REGISTERED', 'FAILED', 'UNKNOWN')),

    -- ΚΑΝΟΝΑΣ: ελάχιστο διάστημα μεταξύ δύο εμβολιασμών ίδιου τύπου για το
    -- ίδιο κατοικίδιο. Το διάστημα [administered_on, next_due_on) δεν μπορεί
    -- να επικαλύπτεται με άλλο του ίδιου pet και τύπου.
    CONSTRAINT ex_vacc_min_interval EXCLUDE USING gist (
        pet_id          WITH =,
        vaccine_type_id WITH =,
        daterange(administered_on, administered_on + min_interval_days) WITH &&
    )
);

CREATE INDEX ix_vacc_pet ON vaccinations (pet_id);
