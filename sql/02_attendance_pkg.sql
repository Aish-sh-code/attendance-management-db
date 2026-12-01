--------------------------------------------------------------------------------
-- 02_attendance_pkg.sql
-- Business logic for QR attendance: session lifecycle, QR scan validation,
-- manual overrides, auto-marking absentees and attendance percentages.
--
-- Transaction control is left to the caller (the app / test script commits),
-- except for log_error which uses an autonomous transaction so errors are
-- recorded even when the caller rolls back.
--------------------------------------------------------------------------------

CREATE OR REPLACE PACKAGE attendance_pkg AS

    -- Attendance status codes
    c_present  CONSTANT CHAR(1) := 'P';
    c_late     CONSTANT CHAR(1) := 'L';
    c_absent   CONSTANT CHAR(1) := 'A';
    c_excused  CONSTANT CHAR(1) := 'E';

    -- Application error codes (raised with RAISE_APPLICATION_ERROR)
    c_err_invalid_qr      CONSTANT PLS_INTEGER := -20001;
    c_err_qr_expired      CONSTANT PLS_INTEGER := -20002;
    c_err_session_state   CONSTANT PLS_INTEGER := -20003;
    c_err_student_invalid CONSTANT PLS_INTEGER := -20004;
    c_err_not_enrolled    CONSTANT PLS_INTEGER := -20005;
    c_err_already_marked  CONSTANT PLS_INTEGER := -20006;
    c_err_invalid_status  CONSTANT PLS_INTEGER := -20007;
    c_err_no_session      CONSTANT PLS_INTEGER := -20008;
    c_err_invalid_arg     CONSTANT PLS_INTEGER := -20009;

    -- Named exceptions so callers can write WHEN attendance_pkg.e_qr_expired
    e_invalid_qr      EXCEPTION; PRAGMA EXCEPTION_INIT(e_invalid_qr,      -20001);
    e_qr_expired      EXCEPTION; PRAGMA EXCEPTION_INIT(e_qr_expired,      -20002);
    e_session_state   EXCEPTION; PRAGMA EXCEPTION_INIT(e_session_state,   -20003);
    e_student_invalid EXCEPTION; PRAGMA EXCEPTION_INIT(e_student_invalid, -20004);
    e_not_enrolled    EXCEPTION; PRAGMA EXCEPTION_INIT(e_not_enrolled,    -20005);
    e_already_marked  EXCEPTION; PRAGMA EXCEPTION_INIT(e_already_marked,  -20006);
    e_invalid_status  EXCEPTION; PRAGMA EXCEPTION_INIT(e_invalid_status,  -20007);
    e_no_session      EXCEPTION; PRAGMA EXCEPTION_INIT(e_no_session,      -20008);
    e_invalid_arg     EXCEPTION; PRAGMA EXCEPTION_INIT(e_invalid_arg,     -20009);

    -- Reason for the current change; read by trg_attendance_audit.
    g_change_reason VARCHAR2(200);

    -- Schedule a lecture for a section. Returns the new session_id.
    FUNCTION create_session (
        p_section_id       IN sections.section_id%TYPE,
        p_start_time       IN TIMESTAMP,
        p_duration_minutes IN PLS_INTEGER DEFAULT 60,
        p_room             IN class_sessions.room%TYPE DEFAULT NULL
    ) RETURN class_sessions.session_id%TYPE;

    -- Open a session for scanning. Generates and returns a fresh QR token
    -- valid for p_valid_minutes.
    FUNCTION open_session (
        p_session_id    IN class_sessions.session_id%TYPE,
        p_valid_minutes IN PLS_INTEGER DEFAULT 15
    ) RETURN class_sessions.qr_token%TYPE;

    -- Called when a student scans the QR code. Returns 'P' or 'L'.
    -- p_scan_time defaults to now; the app passes the device time when it
    -- syncs scans that were captured offline.
    FUNCTION mark_attendance_qr (
        p_qr_token    IN class_sessions.qr_token%TYPE,
        p_roll_no     IN students.roll_no%TYPE,
        p_device_info IN attendance.device_info%TYPE DEFAULT NULL,
        p_scan_time   IN TIMESTAMP DEFAULT SYSTIMESTAMP
    ) RETURN attendance.status%TYPE;

    -- Faculty override: insert or change a student's status for a session.
    PROCEDURE mark_manual (
        p_session_id IN class_sessions.session_id%TYPE,
        p_roll_no    IN students.roll_no%TYPE,
        p_status     IN attendance.status%TYPE,
        p_reason     IN VARCHAR2
    );

    -- Close scanning and mark every enrolled student without a record as
    -- absent. Returns the number of students auto-marked absent.
    PROCEDURE close_session (
        p_session_id   IN  class_sessions.session_id%TYPE,
        p_absent_count OUT PLS_INTEGER
    );

    PROCEDURE cancel_session (
        p_session_id IN class_sessions.session_id%TYPE
    );

    -- Attendance % over CLOSED sessions = (P + L) / (total - E) * 100.
    -- Optional date range; returns NULL if the student is not enrolled.
    FUNCTION get_attendance_pct (
        p_student_id IN students.student_id%TYPE,
        p_section_id IN sections.section_id%TYPE,
        p_from_date  IN DATE DEFAULT NULL,
        p_to_date    IN DATE DEFAULT NULL
    ) RETURN NUMBER;

    -- Writes to error_log in an autonomous transaction.
    PROCEDURE log_error (
        p_module  IN VARCHAR2,
        p_context IN VARCHAR2 DEFAULT NULL
    );

END attendance_pkg;
/

CREATE OR REPLACE PACKAGE BODY attendance_pkg AS

    -- -------------------------------------------------------------------------
    -- Private helpers
    -- -------------------------------------------------------------------------

    -- True for errors raised by this package (expected business errors) which
    -- should propagate without being written to error_log.
    FUNCTION is_business_error (p_code IN PLS_INTEGER) RETURN BOOLEAN IS
    BEGIN
        RETURN p_code BETWEEN -20999 AND -20000;
    END is_business_error;

    PROCEDURE handle_error (p_module IN VARCHAR2, p_context IN VARCHAR2) IS
    BEGIN
        IF NOT is_business_error(SQLCODE) THEN
            log_error(p_module, p_context);
        END IF;
    END handle_error;

    -- Look up an active student by roll number.
    FUNCTION get_active_student_id (p_roll_no IN students.roll_no%TYPE)
        RETURN students.student_id%TYPE
    IS
        v_id     students.student_id%TYPE;
        v_status students.status%TYPE;
    BEGIN
        SELECT student_id, status
          INTO v_id, v_status
          FROM students
         WHERE roll_no = UPPER(TRIM(p_roll_no));

        IF v_status <> 'ACTIVE' THEN
            RAISE_APPLICATION_ERROR(c_err_student_invalid,
                'Student ' || p_roll_no || ' is ' || v_status);
        END IF;
        RETURN v_id;
    EXCEPTION
        WHEN NO_DATA_FOUND THEN
            RAISE_APPLICATION_ERROR(c_err_student_invalid,
                'Unknown roll number: ' || p_roll_no);
    END get_active_student_id;

    PROCEDURE assert_enrolled (
        p_section_id IN sections.section_id%TYPE,
        p_student_id IN students.student_id%TYPE,
        p_roll_no    IN students.roll_no%TYPE
    ) IS
        v_dummy PLS_INTEGER;
    BEGIN
        SELECT 1
          INTO v_dummy
          FROM enrolments
         WHERE section_id = p_section_id
           AND student_id = p_student_id;
    EXCEPTION
        WHEN NO_DATA_FOUND THEN
            RAISE_APPLICATION_ERROR(c_err_not_enrolled,
                'Student ' || p_roll_no || ' is not enrolled in section ' || p_section_id);
    END assert_enrolled;

    -- Lock and return a session row so concurrent open/close calls serialise.
    FUNCTION lock_session (p_session_id IN class_sessions.session_id%TYPE)
        RETURN class_sessions%ROWTYPE
    IS
        v_row class_sessions%ROWTYPE;
    BEGIN
        SELECT *
          INTO v_row
          FROM class_sessions
         WHERE session_id = p_session_id
           FOR UPDATE;
        RETURN v_row;
    EXCEPTION
        WHEN NO_DATA_FOUND THEN
            RAISE_APPLICATION_ERROR(c_err_no_session,
                'Session ' || p_session_id || ' does not exist');
    END lock_session;

    -- -------------------------------------------------------------------------
    -- Public API
    -- -------------------------------------------------------------------------

    FUNCTION create_session (
        p_section_id       IN sections.section_id%TYPE,
        p_start_time       IN TIMESTAMP,
        p_duration_minutes IN PLS_INTEGER DEFAULT 60,
        p_room             IN class_sessions.room%TYPE DEFAULT NULL
    ) RETURN class_sessions.session_id%TYPE
    IS
        v_id class_sessions.session_id%TYPE;
    BEGIN
        IF p_start_time IS NULL OR NVL(p_duration_minutes, 0) <= 0 THEN
            RAISE_APPLICATION_ERROR(c_err_invalid_arg,
                'Start time is required and duration must be positive');
        END IF;

        INSERT INTO class_sessions (section_id, session_date, start_time, end_time, room)
        VALUES (p_section_id,
                TRUNC(CAST(p_start_time AS DATE)),
                p_start_time,
                p_start_time + NUMTODSINTERVAL(p_duration_minutes, 'MINUTE'),
                p_room)
        RETURNING session_id INTO v_id;

        RETURN v_id;
    EXCEPTION
        WHEN OTHERS THEN
            handle_error('attendance_pkg.create_session', 'section_id=' || p_section_id);
            RAISE;
    END create_session;

    FUNCTION open_session (
        p_session_id    IN class_sessions.session_id%TYPE,
        p_valid_minutes IN PLS_INTEGER DEFAULT 15
    ) RETURN class_sessions.qr_token%TYPE
    IS
        v_session class_sessions%ROWTYPE;
        v_token   class_sessions.qr_token%TYPE;
    BEGIN
        IF NVL(p_valid_minutes, 0) <= 0 THEN
            RAISE_APPLICATION_ERROR(c_err_invalid_arg, 'QR validity must be positive');
        END IF;

        v_session := lock_session(p_session_id);

        IF v_session.status NOT IN ('SCHEDULED', 'OPEN') THEN
            RAISE_APPLICATION_ERROR(c_err_session_state,
                'Session ' || p_session_id || ' is ' || v_session.status || ' and cannot be opened');
        END IF;

        -- 32 hex chars from a GUID + 8 random chars: unguessable and unique.
        v_token := RAWTOHEX(SYS_GUID()) || DBMS_RANDOM.STRING('X', 8);

        -- Re-opening an OPEN session rotates the token (stops screenshots of
        -- an old QR code being shared).
        UPDATE class_sessions
           SET status        = 'OPEN',
               qr_token      = v_token,
               qr_expires_at = SYSTIMESTAMP + NUMTODSINTERVAL(p_valid_minutes, 'MINUTE')
         WHERE session_id = p_session_id;

        RETURN v_token;
    EXCEPTION
        WHEN OTHERS THEN
            handle_error('attendance_pkg.open_session', 'session_id=' || p_session_id);
            RAISE;
    END open_session;

    FUNCTION mark_attendance_qr (
        p_qr_token    IN class_sessions.qr_token%TYPE,
        p_roll_no     IN students.roll_no%TYPE,
        p_device_info IN attendance.device_info%TYPE DEFAULT NULL,
        p_scan_time   IN TIMESTAMP DEFAULT SYSTIMESTAMP
    ) RETURN attendance.status%TYPE
    IS
        v_session_id  class_sessions.session_id%TYPE;
        v_section_id  class_sessions.section_id%TYPE;
        v_start_time  class_sessions.start_time%TYPE;
        v_expires_at  class_sessions.qr_expires_at%TYPE;
        v_sess_status class_sessions.status%TYPE;
        v_grace       sections.late_grace_minutes%TYPE;
        v_student_id  students.student_id%TYPE;
        v_status      attendance.status%TYPE;
    BEGIN
        -- 1. Resolve the token to a session
        BEGIN
            SELECT cs.session_id, cs.section_id, cs.start_time, cs.qr_expires_at,
                   cs.status, s.late_grace_minutes
              INTO v_session_id, v_section_id, v_start_time, v_expires_at,
                   v_sess_status, v_grace
              FROM class_sessions cs
              JOIN sections s ON s.section_id = cs.section_id
             WHERE cs.qr_token = p_qr_token;
        EXCEPTION
            WHEN NO_DATA_FOUND THEN
                RAISE_APPLICATION_ERROR(c_err_invalid_qr, 'Invalid QR code');
        END;

        -- 2. Session must be open and token not expired
        IF v_sess_status <> 'OPEN' THEN
            RAISE_APPLICATION_ERROR(c_err_session_state,
                'Session is ' || v_sess_status || ', scanning is closed');
        END IF;

        IF p_scan_time > v_expires_at THEN
            RAISE_APPLICATION_ERROR(c_err_qr_expired,
                'QR code expired at ' || TO_CHAR(v_expires_at, 'HH24:MI:SS'));
        END IF;

        -- 3. Student must exist, be active and enrolled in this section
        v_student_id := get_active_student_id(p_roll_no);
        assert_enrolled(v_section_id, v_student_id, p_roll_no);

        -- 4. Present if within the grace period, otherwise late
        v_status := CASE
                        WHEN p_scan_time <= v_start_time + NUMTODSINTERVAL(v_grace, 'MINUTE')
                        THEN c_present
                        ELSE c_late
                    END;

        -- 5. Insert; the unique key (session_id, student_id) blocks duplicates
        INSERT INTO attendance (session_id, student_id, status, marked_via, scan_time, device_info)
        VALUES (v_session_id, v_student_id, v_status, 'QR', p_scan_time, p_device_info);

        RETURN v_status;
    EXCEPTION
        WHEN DUP_VAL_ON_INDEX THEN
            RAISE_APPLICATION_ERROR(c_err_already_marked,
                'Attendance already recorded for ' || p_roll_no);
        WHEN OTHERS THEN
            handle_error('attendance_pkg.mark_attendance_qr', 'roll_no=' || p_roll_no);
            RAISE;
    END mark_attendance_qr;

    PROCEDURE mark_manual (
        p_session_id IN class_sessions.session_id%TYPE,
        p_roll_no    IN students.roll_no%TYPE,
        p_status     IN attendance.status%TYPE,
        p_reason     IN VARCHAR2
    ) IS
        v_session    class_sessions%ROWTYPE;
        v_student_id students.student_id%TYPE;
        v_status     attendance.status%TYPE := UPPER(p_status);
    BEGIN
        IF v_status NOT IN (c_present, c_late, c_absent, c_excused) OR v_status IS NULL THEN
            RAISE_APPLICATION_ERROR(c_err_invalid_status, 'Invalid status: ' || p_status);
        END IF;
        IF TRIM(p_reason) IS NULL THEN
            RAISE_APPLICATION_ERROR(c_err_invalid_arg, 'A reason is required for manual changes');
        END IF;

        v_session := lock_session(p_session_id);
        IF v_session.status NOT IN ('OPEN', 'CLOSED') THEN
            RAISE_APPLICATION_ERROR(c_err_session_state,
                'Cannot mark attendance for a ' || v_session.status || ' session');
        END IF;

        v_student_id := get_active_student_id(p_roll_no);
        assert_enrolled(v_session.section_id, v_student_id, p_roll_no);

        g_change_reason := SUBSTR(p_reason, 1, 200);   -- picked up by the audit trigger

        MERGE INTO attendance a
        USING (SELECT p_session_id AS session_id, v_student_id AS student_id FROM dual) src
           ON (a.session_id = src.session_id AND a.student_id = src.student_id)
        WHEN MATCHED THEN
            UPDATE SET a.status     = v_status,
                       a.marked_via = 'MANUAL',
                       a.remarks    = SUBSTR(p_reason, 1, 200),
                       a.updated_at = SYSTIMESTAMP
        WHEN NOT MATCHED THEN
            INSERT (session_id, student_id, status, marked_via, remarks)
            VALUES (src.session_id, src.student_id, v_status, 'MANUAL', SUBSTR(p_reason, 1, 200));

        g_change_reason := NULL;
    EXCEPTION
        WHEN OTHERS THEN
            g_change_reason := NULL;
            handle_error('attendance_pkg.mark_manual',
                         'session_id=' || p_session_id || ', roll_no=' || p_roll_no);
            RAISE;
    END mark_manual;

    PROCEDURE close_session (
        p_session_id   IN  class_sessions.session_id%TYPE,
        p_absent_count OUT PLS_INTEGER
    ) IS
        v_session class_sessions%ROWTYPE;
    BEGIN
        v_session := lock_session(p_session_id);
        IF v_session.status <> 'OPEN' THEN
            RAISE_APPLICATION_ERROR(c_err_session_state,
                'Only OPEN sessions can be closed (session is ' || v_session.status || ')');
        END IF;

        g_change_reason := 'Auto-marked absent on session close';

        -- Set-based insert of every enrolled, active student with no record yet
        INSERT INTO attendance (session_id, student_id, status, marked_via)
        SELECT p_session_id, e.student_id, c_absent, 'SYSTEM'
          FROM enrolments e
          JOIN students st ON st.student_id = e.student_id
         WHERE e.section_id = v_session.section_id
           AND st.status = 'ACTIVE'
           AND NOT EXISTS (SELECT 1
                             FROM attendance a
                            WHERE a.session_id = p_session_id
                              AND a.student_id = e.student_id);

        p_absent_count := SQL%ROWCOUNT;
        g_change_reason := NULL;

        -- Invalidate the QR code
        UPDATE class_sessions
           SET status        = 'CLOSED',
               qr_token      = NULL,
               qr_expires_at = NULL
         WHERE session_id = p_session_id;
    EXCEPTION
        WHEN OTHERS THEN
            g_change_reason := NULL;
            handle_error('attendance_pkg.close_session', 'session_id=' || p_session_id);
            RAISE;
    END close_session;

    PROCEDURE cancel_session (
        p_session_id IN class_sessions.session_id%TYPE
    ) IS
        v_session class_sessions%ROWTYPE;
        v_marked  PLS_INTEGER;
    BEGIN
        v_session := lock_session(p_session_id);
        IF v_session.status NOT IN ('SCHEDULED', 'OPEN') THEN
            RAISE_APPLICATION_ERROR(c_err_session_state,
                'Session is already ' || v_session.status);
        END IF;

        SELECT COUNT(*) INTO v_marked FROM attendance WHERE session_id = p_session_id;
        IF v_marked > 0 THEN
            RAISE_APPLICATION_ERROR(c_err_session_state,
                'Cannot cancel: ' || v_marked || ' attendance records already exist');
        END IF;

        UPDATE class_sessions
           SET status = 'CANCELLED', qr_token = NULL, qr_expires_at = NULL
         WHERE session_id = p_session_id;
    EXCEPTION
        WHEN OTHERS THEN
            handle_error('attendance_pkg.cancel_session', 'session_id=' || p_session_id);
            RAISE;
    END cancel_session;

    FUNCTION get_attendance_pct (
        p_student_id IN students.student_id%TYPE,
        p_section_id IN sections.section_id%TYPE,
        p_from_date  IN DATE DEFAULT NULL,
        p_to_date    IN DATE DEFAULT NULL
    ) RETURN NUMBER
    IS
        v_enrolled PLS_INTEGER;
        v_total    PLS_INTEGER;
        v_attended PLS_INTEGER;
        v_excused  PLS_INTEGER;
    BEGIN
        SELECT COUNT(*) INTO v_enrolled
          FROM enrolments
         WHERE student_id = p_student_id AND section_id = p_section_id;
        IF v_enrolled = 0 THEN
            RETURN NULL;
        END IF;

        SELECT COUNT(*),
               COUNT(CASE WHEN a.status IN (c_present, c_late) THEN 1 END),
               COUNT(CASE WHEN a.status = c_excused THEN 1 END)
          INTO v_total, v_attended, v_excused
          FROM class_sessions cs
          LEFT JOIN attendance a
                 ON a.session_id = cs.session_id
                AND a.student_id = p_student_id
         WHERE cs.section_id = p_section_id
           AND cs.status = 'CLOSED'
           AND cs.session_date >= NVL(p_from_date, cs.session_date)
           AND cs.session_date <= NVL(p_to_date,   cs.session_date);

        IF v_total - v_excused <= 0 THEN
            RETURN 100;          -- nothing countable yet
        END IF;
        RETURN ROUND(v_attended * 100 / (v_total - v_excused), 2);
    END get_attendance_pct;

    PROCEDURE log_error (
        p_module  IN VARCHAR2,
        p_context IN VARCHAR2 DEFAULT NULL
    ) IS
        PRAGMA AUTONOMOUS_TRANSACTION;
        v_code NUMBER         := SQLCODE;
        v_msg  VARCHAR2(4000) := SUBSTR(SQLERRM, 1, 4000);
    BEGIN
        INSERT INTO error_log (module, error_code, error_message, backtrace, context_info)
        VALUES (SUBSTR(p_module, 1, 100),
                v_code,
                v_msg,
                SUBSTR(DBMS_UTILITY.FORMAT_ERROR_BACKTRACE, 1, 4000),
                SUBSTR(p_context, 1, 4000));
        COMMIT;
    EXCEPTION
        WHEN OTHERS THEN
            ROLLBACK;     -- never let logging failures mask the original error
    END log_error;

END attendance_pkg;
/
