--------------------------------------------------------------------------------
-- 01_schema.sql
-- Normalised (3NF) schema for the QR Code Attendance Management system.
--
--   departments 1--* students
--   departments 1--* faculty
--   departments 1--* courses 1--* sections *--1 faculty
--   sections    1--* enrolments *--1 students
--   sections    1--* class_sessions 1--* attendance *--1 students
--   attendance  1--* attendance_audit           (written by trigger)
--   monthly_attendance_report                   (written by report procedure)
--   error_log / report_run_log                  (operational logging)
--------------------------------------------------------------------------------

-- ---------------------------------------------------------------------------
-- Master data
-- ---------------------------------------------------------------------------
CREATE TABLE departments (
    dept_id      NUMBER GENERATED ALWAYS AS IDENTITY,
    dept_code    VARCHAR2(10)  NOT NULL,
    dept_name    VARCHAR2(100) NOT NULL,
    created_at   TIMESTAMP DEFAULT SYSTIMESTAMP NOT NULL,
    CONSTRAINT pk_departments PRIMARY KEY (dept_id),
    CONSTRAINT uq_departments_code UNIQUE (dept_code)
);

CREATE TABLE students (
    student_id   NUMBER GENERATED ALWAYS AS IDENTITY,
    roll_no      VARCHAR2(20)  NOT NULL,
    first_name   VARCHAR2(50)  NOT NULL,
    last_name    VARCHAR2(50)  NOT NULL,
    email        VARCHAR2(120) NOT NULL,
    dept_id      NUMBER        NOT NULL,
    admission_year NUMBER(4)   NOT NULL,
    status       VARCHAR2(10)  DEFAULT 'ACTIVE' NOT NULL,
    created_at   TIMESTAMP DEFAULT SYSTIMESTAMP NOT NULL,
    CONSTRAINT pk_students PRIMARY KEY (student_id),
    CONSTRAINT uq_students_roll  UNIQUE (roll_no),
    CONSTRAINT uq_students_email UNIQUE (email),
    CONSTRAINT fk_students_dept FOREIGN KEY (dept_id) REFERENCES departments (dept_id),
    CONSTRAINT ck_students_status CHECK (status IN ('ACTIVE', 'INACTIVE', 'GRADUATED')),
    CONSTRAINT ck_students_email  CHECK (email LIKE '%_@_%._%')
);

CREATE TABLE faculty (
    faculty_id   NUMBER GENERATED ALWAYS AS IDENTITY,
    emp_code     VARCHAR2(20)  NOT NULL,
    full_name    VARCHAR2(100) NOT NULL,
    email        VARCHAR2(120) NOT NULL,
    dept_id      NUMBER        NOT NULL,
    CONSTRAINT pk_faculty PRIMARY KEY (faculty_id),
    CONSTRAINT uq_faculty_code  UNIQUE (emp_code),
    CONSTRAINT uq_faculty_email UNIQUE (email),
    CONSTRAINT fk_faculty_dept FOREIGN KEY (dept_id) REFERENCES departments (dept_id)
);

CREATE TABLE courses (
    course_id    NUMBER GENERATED ALWAYS AS IDENTITY,
    course_code  VARCHAR2(15)  NOT NULL,
    title        VARCHAR2(150) NOT NULL,
    credits      NUMBER(2)     NOT NULL,
    dept_id      NUMBER        NOT NULL,
    CONSTRAINT pk_courses PRIMARY KEY (course_id),
    CONSTRAINT uq_courses_code UNIQUE (course_code),
    CONSTRAINT fk_courses_dept FOREIGN KEY (dept_id) REFERENCES departments (dept_id),
    CONSTRAINT ck_courses_credits CHECK (credits BETWEEN 1 AND 10)
);

-- A section is one offering of a course in a term, taught by one faculty member.
CREATE TABLE sections (
    section_id          NUMBER GENERATED ALWAYS AS IDENTITY,
    course_id           NUMBER       NOT NULL,
    faculty_id          NUMBER       NOT NULL,
    term_code           VARCHAR2(10) NOT NULL,          -- e.g. 2026-ODD
    section_code        VARCHAR2(5)  NOT NULL,          -- e.g. A, B
    late_grace_minutes  NUMBER(3)    DEFAULT 10 NOT NULL,
    min_attendance_pct  NUMBER(5,2)  DEFAULT 75 NOT NULL,
    CONSTRAINT pk_sections PRIMARY KEY (section_id),
    CONSTRAINT uq_sections UNIQUE (course_id, term_code, section_code),
    CONSTRAINT fk_sections_course  FOREIGN KEY (course_id)  REFERENCES courses (course_id),
    CONSTRAINT fk_sections_faculty FOREIGN KEY (faculty_id) REFERENCES faculty (faculty_id),
    CONSTRAINT ck_sections_grace CHECK (late_grace_minutes BETWEEN 0 AND 120),
    CONSTRAINT ck_sections_minpct CHECK (min_attendance_pct BETWEEN 0 AND 100)
);

CREATE TABLE enrolments (
    enrolment_id NUMBER GENERATED ALWAYS AS IDENTITY,
    section_id   NUMBER NOT NULL,
    student_id   NUMBER NOT NULL,
    enrolled_on  DATE DEFAULT TRUNC(SYSDATE) NOT NULL,
    CONSTRAINT pk_enrolments PRIMARY KEY (enrolment_id),
    CONSTRAINT uq_enrolments UNIQUE (section_id, student_id),
    CONSTRAINT fk_enrol_section FOREIGN KEY (section_id) REFERENCES sections (section_id),
    CONSTRAINT fk_enrol_student FOREIGN KEY (student_id) REFERENCES students (student_id)
);

-- ---------------------------------------------------------------------------
-- Transactional data
-- ---------------------------------------------------------------------------
-- One lecture / lab. The faculty app opens it, which generates a short-lived
-- QR token that students scan.
CREATE TABLE class_sessions (
    session_id     NUMBER GENERATED ALWAYS AS IDENTITY,
    section_id     NUMBER        NOT NULL,
    session_date   DATE          NOT NULL,
    start_time     TIMESTAMP     NOT NULL,
    end_time       TIMESTAMP     NOT NULL,
    room           VARCHAR2(20),
    qr_token       VARCHAR2(64),
    qr_expires_at  TIMESTAMP,
    status         VARCHAR2(10)  DEFAULT 'SCHEDULED' NOT NULL,
    CONSTRAINT pk_class_sessions PRIMARY KEY (session_id),
    CONSTRAINT uq_class_sessions_qr UNIQUE (qr_token),
    CONSTRAINT fk_sessions_section FOREIGN KEY (section_id) REFERENCES sections (section_id),
    CONSTRAINT ck_sessions_status CHECK (status IN ('SCHEDULED', 'OPEN', 'CLOSED', 'CANCELLED')),
    CONSTRAINT ck_sessions_time   CHECK (end_time > start_time)
);

CREATE TABLE attendance (
    attendance_id  NUMBER GENERATED ALWAYS AS IDENTITY,
    session_id     NUMBER        NOT NULL,
    student_id     NUMBER        NOT NULL,
    status         CHAR(1)       NOT NULL,          -- P present, L late, A absent, E excused
    marked_via     VARCHAR2(10)  NOT NULL,          -- QR, MANUAL, SYSTEM
    scan_time      TIMESTAMP,
    device_info    VARCHAR2(200),
    remarks        VARCHAR2(200),
    created_at     TIMESTAMP DEFAULT SYSTIMESTAMP NOT NULL,
    updated_at     TIMESTAMP,
    CONSTRAINT pk_attendance PRIMARY KEY (attendance_id),
    CONSTRAINT uq_attendance UNIQUE (session_id, student_id),   -- no duplicate scans
    CONSTRAINT fk_att_session FOREIGN KEY (session_id) REFERENCES class_sessions (session_id),
    CONSTRAINT fk_att_student FOREIGN KEY (student_id) REFERENCES students (student_id),
    CONSTRAINT ck_att_status CHECK (status IN ('P', 'L', 'A', 'E')),
    CONSTRAINT ck_att_via    CHECK (marked_via IN ('QR', 'MANUAL', 'SYSTEM'))
);

-- ---------------------------------------------------------------------------
-- Audit, reporting and logging
-- ---------------------------------------------------------------------------
CREATE TABLE attendance_audit (
    audit_id       NUMBER GENERATED ALWAYS AS IDENTITY,
    attendance_id  NUMBER       NOT NULL,           -- no FK: rows must survive deletes
    session_id     NUMBER       NOT NULL,
    student_id     NUMBER       NOT NULL,
    action         VARCHAR2(6)  NOT NULL,
    old_status     CHAR(1),
    new_status     CHAR(1),
    old_marked_via VARCHAR2(10),
    new_marked_via VARCHAR2(10),
    reason         VARCHAR2(200),
    changed_by     VARCHAR2(128) NOT NULL,
    os_user        VARCHAR2(128),
    client_host    VARCHAR2(128),
    changed_at     TIMESTAMP DEFAULT SYSTIMESTAMP NOT NULL,
    CONSTRAINT pk_attendance_audit PRIMARY KEY (audit_id),
    CONSTRAINT ck_audit_action CHECK (action IN ('INSERT', 'UPDATE', 'DELETE'))
);

CREATE TABLE monthly_attendance_report (
    report_id        NUMBER GENERATED ALWAYS AS IDENTITY,
    report_month     DATE         NOT NULL,          -- always first day of month
    section_id       NUMBER       NOT NULL,
    student_id       NUMBER       NOT NULL,
    total_sessions   NUMBER(4)    NOT NULL,
    present_count    NUMBER(4)    NOT NULL,
    late_count       NUMBER(4)    NOT NULL,
    absent_count     NUMBER(4)    NOT NULL,
    excused_count    NUMBER(4)    NOT NULL,
    attendance_pct   NUMBER(5,2)  NOT NULL,
    is_defaulter     CHAR(1)      NOT NULL,
    generated_at     TIMESTAMP DEFAULT SYSTIMESTAMP NOT NULL,
    CONSTRAINT pk_monthly_report PRIMARY KEY (report_id),
    CONSTRAINT uq_monthly_report UNIQUE (report_month, section_id, student_id),
    CONSTRAINT fk_mrep_section FOREIGN KEY (section_id) REFERENCES sections (section_id),
    CONSTRAINT fk_mrep_student FOREIGN KEY (student_id) REFERENCES students (student_id),
    CONSTRAINT ck_mrep_month CHECK (report_month = TRUNC(report_month, 'MM')),
    CONSTRAINT ck_mrep_pct CHECK (attendance_pct BETWEEN 0 AND 100),
    CONSTRAINT ck_mrep_defaulter CHECK (is_defaulter IN ('Y', 'N'))
);

CREATE TABLE report_run_log (
    run_id          NUMBER GENERATED ALWAYS AS IDENTITY,
    report_month    DATE         NOT NULL,
    section_id      NUMBER,                          -- NULL = all sections
    rows_processed  NUMBER       DEFAULT 0 NOT NULL,
    rows_failed     NUMBER       DEFAULT 0 NOT NULL,
    status          VARCHAR2(10) NOT NULL,
    message         VARCHAR2(4000),
    started_at      TIMESTAMP    NOT NULL,
    finished_at     TIMESTAMP,
    CONSTRAINT pk_report_run_log PRIMARY KEY (run_id),
    CONSTRAINT ck_run_status CHECK (status IN ('RUNNING', 'SUCCESS', 'PARTIAL', 'FAILED'))
);

CREATE TABLE error_log (
    error_id      NUMBER GENERATED ALWAYS AS IDENTITY,
    module        VARCHAR2(100) NOT NULL,
    error_code    NUMBER,
    error_message VARCHAR2(4000),
    backtrace     VARCHAR2(4000),
    context_info  VARCHAR2(4000),
    logged_by     VARCHAR2(128) DEFAULT SYS_CONTEXT('USERENV', 'SESSION_USER'),
    logged_at     TIMESTAMP DEFAULT SYSTIMESTAMP NOT NULL,
    CONSTRAINT pk_error_log PRIMARY KEY (error_id)
);

-- ---------------------------------------------------------------------------
-- Indexes on foreign keys and common lookup paths
-- (PK / UNIQUE constraints already create their own indexes.)
-- ---------------------------------------------------------------------------
CREATE INDEX ix_students_dept      ON students (dept_id);
CREATE INDEX ix_faculty_dept       ON faculty (dept_id);
CREATE INDEX ix_courses_dept       ON courses (dept_id);
CREATE INDEX ix_sections_faculty   ON sections (faculty_id);
CREATE INDEX ix_enrol_student      ON enrolments (student_id);
CREATE INDEX ix_sessions_sect_date ON class_sessions (section_id, session_date);
CREATE INDEX ix_att_student        ON attendance (student_id);
CREATE INDEX ix_audit_att          ON attendance_audit (attendance_id);
CREATE INDEX ix_audit_changed_at   ON attendance_audit (changed_at);
CREATE INDEX ix_mrep_section       ON monthly_attendance_report (section_id);
CREATE INDEX ix_mrep_student       ON monthly_attendance_report (student_id);
