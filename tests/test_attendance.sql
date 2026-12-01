--------------------------------------------------------------------------------
-- tests/test_attendance.sql
-- Self-checking test suite. Run after install + seed:
--     @tests/test_attendance.sql
-- Each test prints PASS/FAIL; the block raises an error at the end if any
-- test failed, so CI / the docker init script exits non-zero.
--
-- Tests use their own section and students (unique per run), so the suite can
-- be run repeatedly without clashing with seed data.
--------------------------------------------------------------------------------
SET SERVEROUTPUT ON SIZE UNLIMITED
WHENEVER SQLERROR EXIT FAILURE ROLLBACK

DECLARE
    v_pass    PLS_INTEGER := 0;
    v_fail    PLS_INTEGER := 0;

    v_sfx     VARCHAR2(10) := TO_CHAR(SYSTIMESTAMP, 'HH24MISSFF2');
    v_section NUMBER;
    v_other_section NUMBER;
    v_s1      VARCHAR2(20) := 'T1' || v_sfx;
    v_s2      VARCHAR2(20) := 'T2' || v_sfx;
    v_s3      VARCHAR2(20) := 'T3' || v_sfx;
    v_out     VARCHAR2(20) := 'T4' || v_sfx;   -- not enrolled
    v_inact   VARCHAR2(20) := 'T5' || v_sfx;   -- inactive
    v_sess    NUMBER;
    v_sess2   NUMBER;
    v_start   TIMESTAMP;
    v_token   VARCHAR2(64);
    v_status  CHAR(1);
    v_count   NUMBER;
    v_count2  NUMBER;
    v_absent  PLS_INTEGER;
    v_pct     NUMBER;
    v_txt     VARCHAR2(4000);
    v_id1     NUMBER;
    v_id2     NUMBER;
    v_id3     NUMBER;
    v_id_out  NUMBER;
    v_last_month DATE := ADD_MONTHS(TRUNC(SYSDATE, 'MM'), -1);

    PROCEDURE ok (p_name VARCHAR2, p_cond BOOLEAN, p_detail VARCHAR2 DEFAULT NULL) IS
    BEGIN
        IF p_cond THEN
            v_pass := v_pass + 1;
            DBMS_OUTPUT.PUT_LINE('PASS  ' || p_name);
        ELSE
            v_fail := v_fail + 1;
            DBMS_OUTPUT.PUT_LINE('FAIL  ' || p_name || CASE WHEN p_detail IS NOT NULL THEN ' -> ' || p_detail END);
        END IF;
    END ok;

    -- Runs a statement that should raise p_code.
    PROCEDURE expect_error (p_name VARCHAR2, p_plsql VARCHAR2, p_code PLS_INTEGER) IS
    BEGIN
        EXECUTE IMMEDIATE p_plsql;
        ok(p_name, FALSE, 'no error raised, expected ' || p_code);
    EXCEPTION
        WHEN OTHERS THEN
            ok(p_name, SQLCODE = p_code, 'got ' || SQLCODE || ' ' || SQLERRM);
    END expect_error;

BEGIN
    DBMS_OUTPUT.PUT_LINE('=== Attendance DB test suite (run ' || v_sfx || ') ===');

    -- ---------------------------------------------------------------- fixtures
    SELECT course_id  INTO v_count  FROM courses WHERE course_code = 'CS301';
    SELECT faculty_id INTO v_count2 FROM faculty WHERE emp_code = 'FAC101';
    INSERT INTO sections (course_id, faculty_id, term_code, section_code, late_grace_minutes)
    VALUES (v_count, v_count2, 'T' || v_sfx, 'T', 10)
    RETURNING section_id INTO v_section;

    SELECT MIN(section_id) INTO v_other_section FROM sections WHERE term_code = '2026-ODD';

    FOR r IN (SELECT COLUMN_VALUE AS roll FROM TABLE(sys.odcivarchar2list(v_s1, v_s2, v_s3, v_out, v_inact))) LOOP
        INSERT INTO students (roll_no, first_name, last_name, email, dept_id, admission_year, status)
        SELECT r.roll, 'Test', r.roll, LOWER(r.roll) || '@test.edu', dept_id, 2024,
               CASE WHEN r.roll = v_inact THEN 'INACTIVE' ELSE 'ACTIVE' END
          FROM departments WHERE dept_code = 'CSE';
    END LOOP;

    INSERT INTO enrolments (section_id, student_id)
    SELECT v_section, student_id FROM students WHERE roll_no IN (v_s1, v_s2, v_s3, v_inact);

    SELECT student_id INTO v_id1    FROM students WHERE roll_no = v_s1;
    SELECT student_id INTO v_id2    FROM students WHERE roll_no = v_s2;
    SELECT student_id INTO v_id3    FROM students WHERE roll_no = v_s3;
    SELECT student_id INTO v_id_out FROM students WHERE roll_no = v_out;

    -- Lecture started 5 minutes ago; grace is 10 minutes
    v_start := SYSTIMESTAMP - INTERVAL '5' MINUTE;
    v_sess  := attendance_pkg.create_session(v_section, v_start, 60, 'LAB-1');
    ok('create_session returns id', v_sess IS NOT NULL);

    -- --------------------------------------------------------- session/QR flow
    expect_error('scan before session opened -> invalid QR',
        'DECLARE s CHAR(1); BEGIN s := attendance_pkg.mark_attendance_qr(''NOPE'', ''' || v_s1 || '''); END;',
        -20001);

    v_token := attendance_pkg.open_session(v_sess, 15);
    ok('open_session returns 40-char token', LENGTH(v_token) = 40);

    v_status := attendance_pkg.mark_attendance_qr(v_token, v_s1, 'test-device');
    ok('scan within grace period -> P', v_status = 'P', 'got ' || v_status);

    v_status := attendance_pkg.mark_attendance_qr(v_token, LOWER(v_s2), NULL,
                                                  v_start + INTERVAL '12' MINUTE);
    ok('scan after grace period -> L (roll no case-insensitive)', v_status = 'L', 'got ' || v_status);

    expect_error('duplicate scan -> -20006',
        'DECLARE s CHAR(1); BEGIN s := attendance_pkg.mark_attendance_qr(''' || v_token || ''', ''' || v_s1 || '''); END;',
        -20006);

    expect_error('unknown token -> -20001',
        'DECLARE s CHAR(1); BEGIN s := attendance_pkg.mark_attendance_qr(''BADTOKEN'', ''' || v_s3 || '''); END;',
        -20001);

    expect_error('scan after QR expiry -> -20002',
        'DECLARE s CHAR(1); BEGIN s := attendance_pkg.mark_attendance_qr(''' || v_token || ''', ''' || v_s3
        || ''', NULL, SYSTIMESTAMP + INTERVAL ''20'' MINUTE); END;',
        -20002);

    expect_error('student not enrolled -> -20005',
        'DECLARE s CHAR(1); BEGIN s := attendance_pkg.mark_attendance_qr(''' || v_token || ''', ''' || v_out || '''); END;',
        -20005);

    expect_error('inactive student -> -20004',
        'DECLARE s CHAR(1); BEGIN s := attendance_pkg.mark_attendance_qr(''' || v_token || ''', ''' || v_inact || '''); END;',
        -20004);

    expect_error('unknown roll number -> -20004',
        'DECLARE s CHAR(1); BEGIN s := attendance_pkg.mark_attendance_qr(''' || v_token || ''', ''NOBODY''); END;',
        -20004);

    -- Re-opening rotates the token: old QR stops working
    v_txt := attendance_pkg.open_session(v_sess, 15);
    ok('re-open rotates token', v_txt <> v_token);
    expect_error('old token rejected after rotation -> -20001',
        'DECLARE s CHAR(1); BEGIN s := attendance_pkg.mark_attendance_qr(''' || v_token || ''', ''' || v_s3 || '''); END;',
        -20001);
    v_token := v_txt;

    -- ------------------------------------------------------------- close flow
    attendance_pkg.close_session(v_sess, v_absent);
    ok('close_session auto-marks 1 absent (inactive student skipped)', v_absent = 1, 'got ' || v_absent);

    SELECT status INTO v_status FROM attendance WHERE session_id = v_sess AND student_id = v_id3;
    ok('absentee recorded as A', v_status = 'A');

    SELECT COUNT(*) INTO v_count FROM class_sessions WHERE session_id = v_sess AND qr_token IS NULL AND status = 'CLOSED';
    ok('closed session has token cleared', v_count = 1);

    expect_error('scan after close -> -20001',
        'DECLARE s CHAR(1); BEGIN s := attendance_pkg.mark_attendance_qr(''' || v_token || ''', ''' || v_s3 || '''); END;',
        -20001);

    expect_error('close an already CLOSED session -> -20003',
        'DECLARE n PLS_INTEGER; BEGIN attendance_pkg.close_session(' || v_sess || ', n); END;', -20003);

    -- --------------------------------------------------------- manual + audit
    attendance_pkg.mark_manual(v_sess, v_s3, 'e', 'Hospital visit');
    SELECT status, marked_via INTO v_status, v_txt FROM attendance WHERE session_id = v_sess AND student_id = v_id3;
    ok('mark_manual updates status to E via MANUAL', v_status = 'E' AND v_txt = 'MANUAL');

    SELECT COUNT(*) INTO v_count
      FROM attendance_audit
     WHERE session_id = v_sess AND student_id = v_id3
       AND action = 'UPDATE' AND old_status = 'A' AND new_status = 'E'
       AND reason = 'Hospital visit' AND changed_by IS NOT NULL;
    ok('audit row captures old/new status and reason', v_count = 1);

    SELECT COUNT(*) INTO v_count FROM attendance_audit WHERE session_id = v_sess AND action = 'INSERT';
    ok('audit has one INSERT per attendance row (3)', v_count = 3, 'got ' || v_count);

    SELECT COUNT(*) INTO v_count FROM attendance_audit
     WHERE session_id = v_sess AND action = 'INSERT' AND reason = 'Auto-marked absent on session close';
    ok('system absentee audit row carries reason', v_count = 1);

    -- direct DML (outside the package) is still audited
    UPDATE attendance SET status = 'P' WHERE session_id = v_sess AND student_id = v_id2;
    SELECT COUNT(*) INTO v_count FROM attendance_audit
     WHERE session_id = v_sess AND student_id = v_id2 AND action = 'UPDATE' AND old_status = 'L';
    ok('direct UPDATE is audited', v_count = 1);

    UPDATE attendance SET remarks = 'note only' WHERE session_id = v_sess AND student_id = v_id2;
    SELECT COUNT(*) INTO v_count FROM attendance_audit
     WHERE session_id = v_sess AND student_id = v_id2 AND action = 'UPDATE';
    ok('remarks-only update not audited', v_count = 1, 'got ' || v_count);

    expect_error('audit table is append-only -> -20100',
        'DELETE FROM attendance_audit WHERE session_id = ' || v_sess, -20100);

    expect_error('manual mark with bad status -> -20007',
        'BEGIN attendance_pkg.mark_manual(' || v_sess || ', ''' || v_s1 || ''', ''X'', ''r''); END;', -20007);
    expect_error('manual mark without reason -> -20009',
        'BEGIN attendance_pkg.mark_manual(' || v_sess || ', ''' || v_s1 || ''', ''A'', '' ''); END;', -20009);
    expect_error('manual mark on missing session -> -20008',
        'BEGIN attendance_pkg.mark_manual(-1, ''' || v_s1 || ''', ''A'', ''r''); END;', -20008);

    -- ------------------------------------------------------------ percentages
    -- s1: P in 1 session -> 100%. Add a second session where s1 is absent -> 50%.
    v_sess2 := attendance_pkg.create_session(v_section, SYSTIMESTAMP - INTERVAL '2' HOUR, 60);
    v_token := attendance_pkg.open_session(v_sess2);
    v_status := attendance_pkg.mark_attendance_qr(v_token, v_s3, NULL, SYSTIMESTAMP - INTERVAL '2' HOUR);
    attendance_pkg.close_session(v_sess2, v_absent);

    v_pct := attendance_pkg.get_attendance_pct(v_id1, v_section);
    ok('get_attendance_pct: 1 of 2 = 50', v_pct = 50, 'got ' || v_pct);

    v_pct := attendance_pkg.get_attendance_pct(v_id3, v_section);
    ok('get_attendance_pct: excused excluded from denominator (1/1 = 100)', v_pct = 100, 'got ' || v_pct);

    v_pct := attendance_pkg.get_attendance_pct(v_id_out, v_section);
    ok('get_attendance_pct: not enrolled -> NULL', v_pct IS NULL);

    -- --------------------------------------------------------------- cancel
    v_sess2 := attendance_pkg.create_session(v_section, SYSTIMESTAMP + INTERVAL '1' DAY, 60);
    attendance_pkg.cancel_session(v_sess2);
    SELECT status INTO v_txt FROM class_sessions WHERE session_id = v_sess2;
    ok('cancel_session on empty session', v_txt = 'CANCELLED');
    expect_error('cancel a session with records -> -20003',
        'BEGIN attendance_pkg.cancel_session(' || v_sess || '); END;', -20003);

    expect_error('create_session with zero duration -> -20009',
        'DECLARE n NUMBER; BEGIN n := attendance_pkg.create_session(' || v_section || ', SYSTIMESTAMP, 0); END;', -20009);

    COMMIT;

    -- ---------------------------------------------------------- monthly report
    prc_monthly_attendance_report(v_last_month);

    SELECT COUNT(*) INTO v_count FROM monthly_attendance_report WHERE report_month = v_last_month;
    SELECT COUNT(*) INTO v_count2
      FROM enrolments e
      JOIN students st ON st.student_id = e.student_id AND st.status = 'ACTIVE'
     WHERE EXISTS (SELECT 1 FROM class_sessions cs
                    WHERE cs.section_id = e.section_id AND cs.status = 'CLOSED'
                      AND cs.session_date >= v_last_month
                      AND cs.session_date <  ADD_MONTHS(v_last_month, 1));
    ok('report has one row per active enrolment with classes', v_count = v_count2 AND v_count > 0,
       v_count || ' vs ' || v_count2);

    SELECT COUNT(*) INTO v_count
      FROM monthly_attendance_report m
     WHERE m.report_month = v_last_month
       AND m.attendance_pct <> attendance_pkg.get_attendance_pct(
               m.student_id, m.section_id, v_last_month, ADD_MONTHS(v_last_month, 1) - 1);
    ok('report % matches get_attendance_pct for every row', v_count = 0, v_count || ' mismatches');

    SELECT COUNT(*) INTO v_count FROM monthly_attendance_report
     WHERE report_month = v_last_month
       AND total_sessions <> present_count + late_count + absent_count + excused_count;
    ok('P + L + A + E = total sessions for every row', v_count = 0, v_count || ' bad rows');

    SELECT COUNT(*) INTO v_count FROM monthly_attendance_report m
      JOIN sections s ON s.section_id = m.section_id
     WHERE m.report_month = v_last_month
       AND m.is_defaulter <> CASE WHEN m.attendance_pct < s.min_attendance_pct THEN 'Y' ELSE 'N' END;
    ok('defaulter flag respects per-section threshold', v_count = 0);

    SELECT COUNT(*) INTO v_count FROM monthly_attendance_report
     WHERE report_month = v_last_month AND is_defaulter = 'Y';
    ok('seed data produces some defaulters', v_count > 0, 'got ' || v_count);

    -- re-run is idempotent
    SELECT COUNT(*) INTO v_count FROM monthly_attendance_report WHERE report_month = v_last_month;
    prc_monthly_attendance_report(v_last_month, p_batch_size => 7);   -- small batches, many fetches
    SELECT COUNT(*) INTO v_count2 FROM monthly_attendance_report WHERE report_month = v_last_month;
    ok('re-run (batch size 7) is idempotent', v_count = v_count2, v_count || ' vs ' || v_count2);

    SELECT status INTO v_txt FROM report_run_log
     WHERE run_id = (SELECT MAX(run_id) FROM report_run_log);
    ok('run logged as SUCCESS', v_txt = 'SUCCESS', 'got ' || v_txt);

    -- single-section run only touches that section
    prc_monthly_attendance_report(v_last_month, v_other_section);
    SELECT COUNT(*) INTO v_count2 FROM monthly_attendance_report WHERE report_month = v_last_month;
    ok('single-section run keeps other sections', v_count = v_count2);

    SELECT COUNT(*) INTO v_count FROM monthly_attendance_report m
      JOIN students st ON st.student_id = m.student_id
     WHERE m.report_month = v_last_month AND st.status <> 'ACTIVE';
    ok('inactive students excluded from report', v_count = 0);

    -- SAVE EXCEPTIONS path: a temporary constraint makes every row under 60%
    -- fail; the run must keep the good rows, log the bad ones and end PARTIAL.
    SELECT COUNT(*), COUNT(CASE WHEN attendance_pct < 60 THEN 1 END)
      INTO v_count, v_count2
      FROM monthly_attendance_report WHERE report_month = v_last_month;
    EXECUTE IMMEDIATE 'ALTER TABLE monthly_attendance_report ADD CONSTRAINT ck_tmp_test CHECK (attendance_pct >= 60) ENABLE NOVALIDATE';
    BEGIN
        prc_monthly_attendance_report(v_last_month, p_batch_size => 7);
    EXCEPTION WHEN OTHERS THEN
        EXECUTE IMMEDIATE 'ALTER TABLE monthly_attendance_report DROP CONSTRAINT ck_tmp_test';
        RAISE;
    END;
    EXECUTE IMMEDIATE 'ALTER TABLE monthly_attendance_report DROP CONSTRAINT ck_tmp_test';

    SELECT status, rows_processed, rows_failed INTO v_txt, v_pct, v_absent
      FROM report_run_log WHERE run_id = (SELECT MAX(run_id) FROM report_run_log);
    ok('bulk errors: run PARTIAL with failed rows counted',
       v_txt = 'PARTIAL' AND v_absent = v_count2 AND v_pct = v_count - v_count2 AND v_count2 > 0,
       v_txt || ' processed=' || v_pct || ' failed=' || v_absent || ' expected_failed=' || v_count2);

    SELECT COUNT(*) INTO v_count FROM error_log
     WHERE module = 'prc_monthly_attendance_report' AND error_code = -2290
       AND context_info LIKE 'run_id=' || (SELECT MAX(run_id) FROM report_run_log) || ',%';
    ok('bulk errors: each failed row logged with ORA-02290', v_count = v_count2,
       v_count || ' vs ' || v_count2);

    prc_monthly_attendance_report(v_last_month);   -- restore full report

    expect_error('future month rejected -> -20009',
        'BEGIN prc_monthly_attendance_report(ADD_MONTHS(SYSDATE, 2)); END;', -20009);

    -- REF CURSOR accessor
    SELECT COUNT(*) INTO v_count2 FROM monthly_attendance_report WHERE report_month = v_last_month;
    DECLARE
        rc   SYS_REFCURSOR;
        n    PLS_INTEGER := 0;
        c1 VARCHAR2(10); c2 VARCHAR2(15); c3 VARCHAR2(5); c4 VARCHAR2(20); c5 VARCHAR2(120);
        n1 NUMBER; n2 NUMBER; n3 NUMBER; n4 NUMBER; n5 NUMBER; n6 NUMBER; f CHAR(1);
    BEGIN
        rc := fn_get_monthly_report(v_last_month);
        LOOP
            FETCH rc INTO c1, c2, c3, c4, c5, n1, n2, n3, n4, n5, n6, f;
            EXIT WHEN rc%NOTFOUND;
            n := n + 1;
        END LOOP;
        CLOSE rc;
        ok('fn_get_monthly_report returns all rows', n = v_count2, n || ' vs ' || v_count2);
    END;

    -- ---------------------------------------------------------------- summary
    DBMS_OUTPUT.PUT_LINE('=== ' || v_pass || ' passed, ' || v_fail || ' failed ===');
    IF v_fail > 0 THEN
        RAISE_APPLICATION_ERROR(-20999, v_fail || ' test(s) failed');
    END IF;
END;
/
