-- uninstall.sql - drops every object created by install.sql
SET SERVEROUTPUT ON
BEGIN
    FOR o IN (SELECT object_name, object_type
                FROM user_objects
               WHERE object_type IN ('VIEW', 'PROCEDURE', 'FUNCTION', 'PACKAGE', 'TRIGGER')
                 AND object_name IN ('V_STUDENT_ATTENDANCE_SUMMARY', 'V_SESSION_HEADCOUNT',
                                     'PRC_MONTHLY_ATTENDANCE_REPORT', 'FN_GET_MONTHLY_REPORT',
                                     'ATTENDANCE_PKG', 'TRG_ATTENDANCE_AUDIT',
                                     'TRG_ATTENDANCE_AUDIT_READONLY')) LOOP
        EXECUTE IMMEDIATE 'DROP ' || o.object_type || ' ' || o.object_name;
    END LOOP;
    FOR t IN (SELECT COLUMN_VALUE AS tname FROM TABLE(sys.odcivarchar2list(
                'MONTHLY_ATTENDANCE_REPORT', 'ATTENDANCE_AUDIT', 'ATTENDANCE', 'CLASS_SESSIONS',
                'ENROLMENTS', 'SECTIONS', 'COURSES', 'FACULTY', 'STUDENTS', 'DEPARTMENTS',
                'REPORT_RUN_LOG', 'ERROR_LOG'))) LOOP
        BEGIN
            EXECUTE IMMEDIATE 'DROP TABLE ' || t.tname || ' CASCADE CONSTRAINTS PURGE';
        EXCEPTION WHEN OTHERS THEN
            IF SQLCODE <> -942 THEN RAISE; END IF;   -- table does not exist
        END;
    END LOOP;
    DBMS_OUTPUT.PUT_LINE('Attendance schema objects dropped');
END;
/
