# Attendance Management Database (Oracle PL/SQL)

> **Status: in progress.** This rebuilds the database layer of my QR Code Attendance system in Oracle.

The faculty app opens a lecture and shows a short-lived QR code. Students scan it, and
the database decides whether the scan is valid and whether the student is on time or late.
When the lecture closes, the database marks absentees, and every month it produces a
defaulter report. All of these rules live in the database, in PL/SQL, so every client
(web, mobile, admin scripts) gets the same behaviour.

| Area | What's in it |
|---|---|
| **Normalised schema** | 12 tables in 3NF, with identity PKs, FK/UNIQUE/CHECK constraints and FK indexes |
| **PL/SQL package** | `attendance_pkg`: session lifecycle, QR validation, late detection, manual overrides, auto-absent, attendance %, named exceptions |
| **Audit trigger** | `trg_attendance_audit` records who, when, from where, old → new status and why; the audit table is append-only |
| **Monthly report** | `prc_monthly_attendance_report`: explicit cursor, `BULK COLLECT … LIMIT`, `FORALL … SAVE EXCEPTIONS`, run log, re-runnable |
| **Tests** | 47 self-checking PL/SQL tests, run automatically when the Docker container starts |

## Quick start

You need Docker. The database is Oracle Database 23ai Free (`gvenzl/oracle-free`).

```bash
docker compose up -d
```

```bash
docker logs -f attendance-oracle      # wait for: === 47 passed, 0 failed ===  …  DATABASE IS READY TO USE!
```

On first start, the container creates the `attendance` schema, installs everything, seeds
one month of data and runs the test suite. To connect from SQL Developer, DBeaver or SQLcl:

| Host | Port | Service | User | Password |
|---|---|---|---|---|
| localhost | 1521 | FREEPDB1 | attendance | Attend_123 |

To reinstall from scratch, run `docker compose down -v && docker compose up -d`.

**Using an existing Oracle 19c+ database (no Docker):**

```bash
sqlplus attendance/<pwd>@//host:1521/<service> @install.sql Y
```

```bash
sqlplus attendance/<pwd>@//host:1521/<service> @tests/test_attendance.sql
```

## Schema

```mermaid
erDiagram
    DEPARTMENTS ||--o{ STUDENTS : has
    DEPARTMENTS ||--o{ FACULTY : employs
    DEPARTMENTS ||--o{ COURSES : offers
    COURSES ||--o{ SECTIONS : "offered as"
    FACULTY ||--o{ SECTIONS : teaches
    SECTIONS ||--o{ ENROLMENTS : has
    STUDENTS ||--o{ ENROLMENTS : "enrols in"
    SECTIONS ||--o{ CLASS_SESSIONS : schedules
    CLASS_SESSIONS ||--o{ ATTENDANCE : records
    STUDENTS ||--o{ ATTENDANCE : "marked in"
    ATTENDANCE ||--o{ ATTENDANCE_AUDIT : "audited by"
    SECTIONS ||--o{ MONTHLY_ATTENDANCE_REPORT : summarised
    STUDENTS ||--o{ MONTHLY_ATTENDANCE_REPORT : summarised

    STUDENTS { number student_id PK
               varchar roll_no UK
               number dept_id FK
               varchar status }
    SECTIONS { number section_id PK
               number course_id FK
               number faculty_id FK
               number late_grace_minutes
               number min_attendance_pct }
    CLASS_SESSIONS { number session_id PK
                     number section_id FK
                     timestamp start_time
                     varchar qr_token UK
                     timestamp qr_expires_at
                     varchar status }
    ATTENDANCE { number attendance_id PK
                 number session_id FK
                 number student_id FK
                 char status "P L A E"
                 varchar marked_via "QR MANUAL SYSTEM" }
```

There are also two operational tables: `report_run_log`, which records one row per report
run, and `error_log`, which stores unexpected errors with their backtrace.

**Design decisions**

- **3NF:** attributes such as course title, faculty name and department live in exactly one
  place. A *section* (course × term × faculty) separates the course catalogue from each
  term's offering, so the grace period and minimum % can be set per section.
- **Data rules enforced by constraints, not just code:** `UNIQUE (session_id, student_id)`
  makes duplicate scans impossible even under concurrent requests. CHECK constraints guard
  status codes, percentages and time ranges.
- **`attendance_audit` has no FK to `attendance`**, so the history survives even if a row
  is deleted.
- **`monthly_attendance_report` is stored rather than computed on the fly.** This freezes
  the month's figures for sign-off, while the `v_student_attendance_summary` view stays live.

## `attendance_pkg`

| Routine | Purpose |
|---|---|
| `create_session(section, start, minutes, room)` | Schedule a lecture |
| `open_session(session, valid_minutes)` → token | Open it for scanning and generate a 40-char token (`SYS_GUID` + random). Calling it again rotates the token, so screenshots of an old QR code stop working |
| `mark_attendance_qr(token, roll_no, device, scan_time)` → `P`/`L` | Validates the token, session state, expiry, student and enrolment, then marks the student present or late depending on the section's grace period |
| `mark_manual(session, roll_no, status, reason)` | Faculty override via `MERGE`. A reason is required and ends up in the audit trail |
| `close_session(session, OUT absent_count)` | One set-based `INSERT … SELECT` marks every remaining active student absent, then clears the token |
| `cancel_session(session)` | Allowed only while the session has no attendance records |
| `get_attendance_pct(student, section, from, to)` | `(P + L) / (total − E) × 100` over closed sessions |
| `log_error(module, context)` | `AUTONOMOUS_TRANSACTION`, so the log row survives the caller's rollback |

**Error handling:** business rules raise documented codes, and each one also has a named
exception, so callers can write `WHEN attendance_pkg.e_qr_expired THEN …`.

| Code | Exception | Meaning |
|---|---|---|
| -20001 | `e_invalid_qr` | Unknown, rotated or closed token |
| -20002 | `e_qr_expired` | Scanned after `qr_expires_at` |
| -20003 | `e_session_state` | Invalid lifecycle transition |
| -20004 | `e_student_invalid` | Unknown or inactive student |
| -20005 | `e_not_enrolled` | Student is not in this section |
| -20006 | `e_already_marked` | Duplicate scan (mapped from `DUP_VAL_ON_INDEX`) |
| -20007 | `e_invalid_status` | Status is not P/L/A/E |
| -20008 | `e_no_session` | Session does not exist |
| -20009 | `e_invalid_arg` | Bad parameter |

Unexpected errors (anything outside -20000…-20999) are written to `error_log` together with
`DBMS_UTILITY.FORMAT_ERROR_BACKTRACE`, then re-raised.

Rows are locked with `SELECT … FOR UPDATE`, so concurrent open, close and override calls
on the same session run one at a time. The package never commits: transaction control
belongs to the caller.

## Audit trigger

`trg_attendance_audit` is an `AFTER INSERT OR DELETE OR UPDATE OF status, marked_via` row
trigger. It fires for **any** change, including a direct `UPDATE` from SQL Developer, not
just changes made through the package. For each change it records:

- the action, old and new status, and old and new channel
- the reason, taken from `attendance_pkg.g_change_reason` when the package sets it
- the `SESSION_USER`, `OS_USER` and `HOST` from `SYS_CONTEXT('USERENV', …)`

Updates that change nothing are skipped. A second statement-level trigger blocks
`UPDATE`/`DELETE` on `attendance_audit` (error -20100), which makes the table append-only.

```
AUDIT_ID ACTION O N REASON                         CHANGED_BY
-------- ------ - - ------------------------------ ----------
     885 UPDATE A E Medical certificate submitted  ATTENDANCE
     890 UPDATE A E Hospital visit                 ATTENDANCE
```

## Monthly report procedure

```sql
EXEC prc_monthly_attendance_report(DATE '2026-11-01');                  -- all sections
EXEC prc_monthly_attendance_report(DATE '2026-11-01', p_section_id => 1);
SELECT * FROM monthly_attendance_report WHERE report_month = DATE '2026-11-01';
-- or from the app:  fn_get_monthly_report(DATE '2026-11-01')  -> SYS_REFCURSOR
```

1. **Validate input:** the month must not be NULL or in the future, and the batch size
   must be positive.
2. **Log the start:** write a `RUNNING` row to `report_run_log` in an autonomous
   transaction, so the row survives even if the report rolls back.
3. **Delete the month's existing rows**, which makes reruns idempotent.
4. **Fetch the data:** open the parameterised cursor `c_stats`, which joins enrolments
   (active students only) to closed sessions and attendance. Then
   `FETCH … BULK COLLECT INTO … LIMIT p_batch_size`, so memory use stays bounded however
   large the term gets.
5. **Compute the figures** for each row in PL/SQL: the percentage and the defaulter flag,
   using the section's own threshold.
6. **Insert the batch** with `FORALL … SAVE EXCEPTIONS`. If any rows fail, `ORA-24381` is
   caught, each failure is logged from `SQL%BULK_EXCEPTIONS` with the offending
   section/student, and the good rows in the batch are kept.
7. **Commit**, mark the run `SUCCESS` or `PARTIAL`, and print the defaulter list.
8. **On any other error:** close the cursor, roll back, write to `error_log`, mark the run
   `FAILED`, and re-raise.

```
Monthly report 2026-11 | run 1 | rows 68 | failed 0
  DEFAULTER CSE24010    Diya Kulkarni         CS301-A       41.67%
  DEFAULTER CSE24020    Tanvi Kulkarni        CS301-A       53.85%
  DEFAULTER ENTC24040   Tanvi Kulkarni        ET310-A       61.54%
  ...
```

## Tests

`tests/test_attendance.sql` creates its own section and students (with a unique suffix
per run), so it can be run any number of times. It covers:

- **QR flow:** on time vs late, case-insensitive roll numbers, duplicate scans, invalid,
  expired and rotated tokens, students who are not enrolled or inactive
- **Lifecycle:** close marks absentees and skips inactive students, scanning after close
  fails, closing twice fails, cancel rules
- **Audit:** inserts, updates with reasons, direct DML, no-op updates skipped,
  append-only enforcement
- **Percentages:** excused sessions are left out of the denominator
- **Report:**
  - row counts, and every row's % matches `get_attendance_pct`
  - P+L+A+E = total
  - defaulter thresholds, idempotent reruns with a batch size of 7, single-section runs
  - **`SAVE EXCEPTIONS` path:** a temporary constraint forces failures, and the run must
    end `PARTIAL` with each failed row logged
  - the REF CURSOR accessor

## Project layout

```
install.sql                 master install (runs sql/01..06, fails on invalid objects)
uninstall.sql               drops everything
sql/01_schema.sql           tables, constraints, indexes
sql/02_attendance_pkg.sql   package spec + body
sql/03_audit_trigger.sql    audit + append-only triggers
sql/04_monthly_report.sql   report procedure + REF CURSOR function
sql/05_views.sql            summary / headcount views
sql/06_seed_data.sql        sample data generated through the package
tests/test_attendance.sql   test suite
docker-compose.yml          Oracle 23ai Free + auto install/test
docker/init/                container init hook
```

## Roadmap

- [ ] Hook the existing QR app up to the package via ORDS REST endpoints
- [ ] Geo-fencing / device binding on scans
- [ ] Partition `attendance` and `attendance_audit` by term
- [ ] `DBMS_SCHEDULER` job to generate the report on the 1st of each month
- [ ] utPLSQL migration for the test suite
