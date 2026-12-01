--------------------------------------------------------------------------------
-- 05_views.sql
-- Read-only views for the app and dashboards.
--------------------------------------------------------------------------------

-- Live (all-time) attendance per student per section, closed sessions only.
CREATE OR REPLACE VIEW v_student_attendance_summary AS
SELECT st.student_id,
       st.roll_no,
       st.first_name || ' ' || st.last_name                     AS student_name,
       sec.section_id,
       c.course_code,
       sec.section_code,
       sec.term_code,
       COUNT(cs.session_id)                                     AS total_sessions,
       COUNT(CASE WHEN a.status IN ('P', 'L') THEN 1 END)       AS attended,
       COUNT(CASE WHEN a.status = 'E' THEN 1 END)               AS excused,
       CASE
           WHEN COUNT(cs.session_id) - COUNT(CASE WHEN a.status = 'E' THEN 1 END) = 0 THEN 100
           ELSE ROUND(COUNT(CASE WHEN a.status IN ('P', 'L') THEN 1 END) * 100
                      / (COUNT(cs.session_id) - COUNT(CASE WHEN a.status = 'E' THEN 1 END)), 2)
       END                                                      AS attendance_pct,
       sec.min_attendance_pct
  FROM enrolments e
  JOIN students st  ON st.student_id = e.student_id
  JOIN sections sec ON sec.section_id = e.section_id
  JOIN courses c    ON c.course_id = sec.course_id
  LEFT JOIN class_sessions cs
         ON cs.section_id = e.section_id AND cs.status = 'CLOSED'
  LEFT JOIN attendance a
         ON a.session_id = cs.session_id AND a.student_id = e.student_id
 GROUP BY st.student_id, st.roll_no, st.first_name, st.last_name,
          sec.section_id, c.course_code, sec.section_code, sec.term_code,
          sec.min_attendance_pct;

-- Per-session headcount, handy for the faculty dashboard.
CREATE OR REPLACE VIEW v_session_headcount AS
SELECT cs.session_id,
       c.course_code || '-' || sec.section_code              AS class_name,
       cs.session_date,
       cs.status                                             AS session_status,
       (SELECT COUNT(*) FROM enrolments e WHERE e.section_id = cs.section_id) AS enrolled,
       COUNT(CASE WHEN a.status = 'P' THEN 1 END)            AS present,
       COUNT(CASE WHEN a.status = 'L' THEN 1 END)            AS late,
       COUNT(CASE WHEN a.status = 'A' THEN 1 END)            AS absent,
       COUNT(CASE WHEN a.status = 'E' THEN 1 END)            AS excused
  FROM class_sessions cs
  JOIN sections sec ON sec.section_id = cs.section_id
  JOIN courses c    ON c.course_id = sec.course_id
  LEFT JOIN attendance a ON a.session_id = cs.session_id
 GROUP BY cs.session_id, cs.section_id, c.course_code, sec.section_code,
          cs.session_date, cs.status;
