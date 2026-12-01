--------------------------------------------------------------------------------
-- 04_monthly_report.sql
-- prc_monthly_attendance_report
--   Builds monthly_attendance_report for a month (and optionally one section).
--
--   * explicit parameterised cursor over enrolments x CLOSED sessions
--   * BULK COLLECT ... LIMIT to fetch in batches (bounded PGA memory)
--   * FORALL ... SAVE EXCEPTIONS to insert each batch; bad rows are logged
--     individually from SQL%BULK_EXCEPTIONS instead of failing the whole run
--   * re-runnable: deletes the month's existing rows first
--   * every run is recorded in report_run_log (RUNNING -> SUCCESS/PARTIAL/FAILED)
--   * prints a defaulter list via DBMS_OUTPUT
--------------------------------------------------------------------------------

CREATE OR REPLACE PROCEDURE prc_monthly_attendance_report (
    p_month      IN DATE,                             -- any date in the month
    p_section_id IN sections.section_id%TYPE DEFAULT NULL,
    p_batch_size IN PLS_INTEGER DEFAULT 500
) IS
    -- One row per enrolled student per section, aggregated over the month.
    CURSOR c_stats (cp_from DATE, cp_to DATE, cp_section NUMBER) IS
        SELECT e.section_id,
               e.student_id,
               COUNT(cs.session_id)                                AS total_sessions,
               COUNT(CASE WHEN a.status = 'P' THEN 1 END)          AS present_count,
               COUNT(CASE WHEN a.status = 'L' THEN 1 END)          AS late_count,
               -- a closed session with no record at all also counts as absent
               COUNT(CASE WHEN cs.session_id IS NOT NULL
                           AND (a.status = 'A' OR a.status IS NULL) THEN 1 END)
                                                                   AS absent_count,
               COUNT(CASE WHEN a.status = 'E' THEN 1 END)          AS excused_count,
               MAX(sec.min_attendance_pct)                         AS min_pct
          FROM enrolments e
          JOIN students st  ON st.student_id = e.student_id
                           AND st.status = 'ACTIVE'      -- inactive students excluded
          JOIN sections sec ON sec.section_id = e.section_id
          LEFT JOIN class_sessions cs
                 ON cs.section_id = e.section_id
                AND cs.status = 'CLOSED'
                AND cs.session_date >= cp_from
                AND cs.session_date <  cp_to
          LEFT JOIN attendance a
                 ON a.session_id = cs.session_id
                AND a.student_id = e.student_id
         WHERE (cp_section IS NULL OR e.section_id = cp_section)
         GROUP BY e.section_id, e.student_id
        HAVING COUNT(cs.session_id) > 0                  -- skip sections with no classes
         ORDER BY e.section_id, e.student_id;

    TYPE t_stats_tab IS TABLE OF c_stats%ROWTYPE;
    TYPE t_pct_tab   IS TABLE OF monthly_attendance_report.attendance_pct%TYPE
                        INDEX BY PLS_INTEGER;
    TYPE t_flag_tab  IS TABLE OF monthly_attendance_report.is_defaulter%TYPE
                        INDEX BY PLS_INTEGER;

    l_stats      t_stats_tab;
    l_pct        t_pct_tab;
    l_flag       t_flag_tab;

    v_month_from DATE;
    v_month_to   DATE;
    v_run_id     report_run_log.run_id%TYPE;
    v_processed  PLS_INTEGER := 0;
    v_failed     PLS_INTEGER := 0;
    v_countable  PLS_INTEGER;
    v_err_idx    PLS_INTEGER;
    v_err_code   PLS_INTEGER;
    v_err_msg    VARCHAR2(512);

    e_bulk_errors EXCEPTION;
    PRAGMA EXCEPTION_INIT(e_bulk_errors, -24381);

    -- Run-log writes are autonomous so they survive a rollback of the report.
    PROCEDURE start_run IS
        PRAGMA AUTONOMOUS_TRANSACTION;
    BEGIN
        INSERT INTO report_run_log (report_month, section_id, status, started_at)
        VALUES (v_month_from, p_section_id, 'RUNNING', SYSTIMESTAMP)
        RETURNING run_id INTO v_run_id;
        COMMIT;
    END start_run;

    PROCEDURE finish_run (p_status IN VARCHAR2, p_message IN VARCHAR2) IS
        PRAGMA AUTONOMOUS_TRANSACTION;
    BEGIN
        UPDATE report_run_log
           SET status         = p_status,
               rows_processed = v_processed,
               rows_failed    = v_failed,
               message        = SUBSTR(p_message, 1, 4000),
               finished_at    = SYSTIMESTAMP
         WHERE run_id = v_run_id;
        COMMIT;
    END finish_run;
BEGIN
    -- ---- validate input -----------------------------------------------------
    IF p_month IS NULL THEN
        RAISE_APPLICATION_ERROR(-20009, 'p_month is required');
    END IF;
    IF NVL(p_batch_size, 0) <= 0 THEN
        RAISE_APPLICATION_ERROR(-20009, 'p_batch_size must be positive');
    END IF;

    v_month_from := TRUNC(p_month, 'MM');
    v_month_to   := ADD_MONTHS(v_month_from, 1);

    IF v_month_from > TRUNC(SYSDATE, 'MM') THEN
        RAISE_APPLICATION_ERROR(-20009,
            'Cannot report on a future month: ' || TO_CHAR(v_month_from, 'YYYY-MM'));
    END IF;

    start_run;

    -- ---- make the run idempotent ---------------------------------------------
    DELETE FROM monthly_attendance_report
     WHERE report_month = v_month_from
       AND (p_section_id IS NULL OR section_id = p_section_id);

    -- ---- fetch in batches and bulk insert ------------------------------------
    OPEN c_stats(v_month_from, v_month_to, p_section_id);
    LOOP
        FETCH c_stats BULK COLLECT INTO l_stats LIMIT p_batch_size;
        EXIT WHEN l_stats.COUNT = 0;

        -- derive % and defaulter flag in PL/SQL
        l_pct.DELETE;
        l_flag.DELETE;
        FOR i IN 1 .. l_stats.COUNT LOOP
            v_countable := l_stats(i).total_sessions - l_stats(i).excused_count;
            l_pct(i) := CASE
                            WHEN v_countable <= 0 THEN 100
                            ELSE ROUND((l_stats(i).present_count + l_stats(i).late_count)
                                       * 100 / v_countable, 2)
                        END;
            l_flag(i) := CASE WHEN l_pct(i) < l_stats(i).min_pct THEN 'Y' ELSE 'N' END;
        END LOOP;

        BEGIN
            FORALL i IN 1 .. l_stats.COUNT SAVE EXCEPTIONS
                INSERT INTO monthly_attendance_report (
                    report_month, section_id, student_id, total_sessions,
                    present_count, late_count, absent_count, excused_count,
                    attendance_pct, is_defaulter
                ) VALUES (
                    v_month_from, l_stats(i).section_id, l_stats(i).student_id,
                    l_stats(i).total_sessions, l_stats(i).present_count,
                    l_stats(i).late_count, l_stats(i).absent_count,
                    l_stats(i).excused_count, l_pct(i), l_flag(i)
                );
            v_processed := v_processed + l_stats.COUNT;
        EXCEPTION
            WHEN e_bulk_errors THEN
                -- log each failed row, keep the rest of the batch
                FOR j IN 1 .. SQL%BULK_EXCEPTIONS.COUNT LOOP
                    -- SQLERRM / SQL%BULK_EXCEPTIONS can't be used inside SQL,
                    -- so copy them into variables first
                    v_err_idx  := SQL%BULK_EXCEPTIONS(j).ERROR_INDEX;
                    v_err_code := -SQL%BULK_EXCEPTIONS(j).ERROR_CODE;
                    v_err_msg  := SQLERRM(v_err_code);
                    v_failed   := v_failed + 1;
                    INSERT INTO error_log (module, error_code, error_message, context_info)
                    VALUES ('prc_monthly_attendance_report',
                            v_err_code,
                            v_err_msg,
                            'run_id=' || v_run_id
                            || ', section_id=' || l_stats(v_err_idx).section_id
                            || ', student_id=' || l_stats(v_err_idx).student_id);
                END LOOP;
                v_processed := v_processed + l_stats.COUNT - SQL%BULK_EXCEPTIONS.COUNT;
        END;

        EXIT WHEN c_stats%NOTFOUND;   -- last (partial) batch handled
    END LOOP;
    CLOSE c_stats;

    COMMIT;

    finish_run(CASE WHEN v_failed = 0 THEN 'SUCCESS' ELSE 'PARTIAL' END,
               'Report for ' || TO_CHAR(v_month_from, 'YYYY-MM'));

    -- ---- summary + defaulter list ---------------------------------------------
    DBMS_OUTPUT.PUT_LINE('Monthly report ' || TO_CHAR(v_month_from, 'YYYY-MM')
                         || ' | run ' || v_run_id
                         || ' | rows ' || v_processed
                         || ' | failed ' || v_failed);

    FOR r IN (SELECT st.roll_no,
                     st.first_name || ' ' || st.last_name AS student_name,
                     c.course_code || '-' || sec.section_code AS class_name,
                     m.attendance_pct
                FROM monthly_attendance_report m
                JOIN students st ON st.student_id = m.student_id
                JOIN sections sec ON sec.section_id = m.section_id
                JOIN courses c ON c.course_id = sec.course_id
               WHERE m.report_month = v_month_from
                 AND m.is_defaulter = 'Y'
                 AND (p_section_id IS NULL OR m.section_id = p_section_id)
               ORDER BY m.attendance_pct, st.roll_no)
    LOOP
        DBMS_OUTPUT.PUT_LINE('  DEFAULTER ' || RPAD(r.roll_no, 12) || RPAD(r.student_name, 22)
                             || RPAD(r.class_name, 12) || TO_CHAR(r.attendance_pct, '990.00') || '%');
    END LOOP;

EXCEPTION
    WHEN OTHERS THEN
        IF c_stats%ISOPEN THEN
            CLOSE c_stats;
        END IF;
        ROLLBACK;
        attendance_pkg.log_error('prc_monthly_attendance_report',
                                 'month=' || TO_CHAR(p_month, 'YYYY-MM')
                                 || ', section_id=' || p_section_id);
        IF v_run_id IS NOT NULL THEN
            v_err_msg := SUBSTR(SQLERRM, 1, 512);
            finish_run('FAILED', v_err_msg);
        END IF;
        RAISE;
END prc_monthly_attendance_report;
/

-- Convenience accessor for the app / reporting tools: returns a REF CURSOR
-- over a month's report.
CREATE OR REPLACE FUNCTION fn_get_monthly_report (
    p_month      IN DATE,
    p_section_id IN sections.section_id%TYPE DEFAULT NULL
) RETURN SYS_REFCURSOR
IS
    v_rc SYS_REFCURSOR;
BEGIN
    OPEN v_rc FOR
        SELECT TO_CHAR(m.report_month, 'YYYY-MM')        AS month,
               c.course_code, sec.section_code,
               st.roll_no, st.first_name || ' ' || st.last_name AS student_name,
               m.total_sessions, m.present_count, m.late_count,
               m.absent_count, m.excused_count,
               m.attendance_pct, m.is_defaulter
          FROM monthly_attendance_report m
          JOIN sections sec ON sec.section_id = m.section_id
          JOIN courses  c   ON c.course_id = sec.course_id
          JOIN students st  ON st.student_id = m.student_id
         WHERE m.report_month = TRUNC(p_month, 'MM')
           AND (p_section_id IS NULL OR m.section_id = p_section_id)
         ORDER BY c.course_code, sec.section_code, st.roll_no;
    RETURN v_rc;
END fn_get_monthly_report;
/
