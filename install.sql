--------------------------------------------------------------------------------
-- install.sql  -  master install script
-- Usage (as the schema owner):
--   sqlplus attendance/<password>@//localhost:1521/FREEPDB1 @install.sql
-- Set seed=N to skip sample data:  @install.sql N
--------------------------------------------------------------------------------
WHENEVER SQLERROR EXIT FAILURE ROLLBACK
SET ECHO OFF FEEDBACK ON SERVEROUTPUT ON SIZE UNLIMITED LINESIZE 200 VERIFY OFF
DEFINE seed = '&1'

PROMPT ==> 01 schema
@@sql/01_schema.sql
PROMPT ==> 02 attendance_pkg
@@sql/02_attendance_pkg.sql
PROMPT ==> 03 audit trigger
@@sql/03_audit_trigger.sql
PROMPT ==> 04 monthly report
@@sql/04_monthly_report.sql
PROMPT ==> 05 views
@@sql/05_views.sql

PROMPT ==> checking for invalid objects
COLUMN object_name FORMAT A35
SELECT object_name, object_type FROM user_objects WHERE status <> 'VALID';
SHOW ERRORS
DECLARE
    v_invalid PLS_INTEGER;
BEGIN
    SELECT COUNT(*) INTO v_invalid FROM user_objects WHERE status <> 'VALID';
    IF v_invalid > 0 THEN
        RAISE_APPLICATION_ERROR(-20000, v_invalid || ' invalid object(s) after install');
    END IF;
END;
/

PROMPT ==> 06 seed data
@@sql/06_seed_data.sql

PROMPT ==> install complete
