--------------------------------------------------------------------------------
-- 03_audit_trigger.sql
-- Row-level audit trail for every insert, status change and delete on
-- attendance, whether it comes from the package, a manual UPDATE in SQL
-- Developer, or anything else. Records who made the change, from which
-- machine, and why (attendance_pkg.g_change_reason, when set).
--------------------------------------------------------------------------------

CREATE OR REPLACE TRIGGER trg_attendance_audit
    AFTER INSERT OR DELETE OR UPDATE OF status, marked_via
    ON attendance
    FOR EACH ROW
DECLARE
    v_action attendance_audit.action%TYPE;
BEGIN
    v_action := CASE
                    WHEN INSERTING THEN 'INSERT'
                    WHEN UPDATING  THEN 'UPDATE'
                    ELSE                'DELETE'
                END;

    -- Skip no-op updates (status and channel unchanged)
    IF UPDATING
       AND :OLD.status = :NEW.status
       AND :OLD.marked_via = :NEW.marked_via
    THEN
        RETURN;
    END IF;

    INSERT INTO attendance_audit (
        attendance_id, session_id, student_id, action,
        old_status, new_status, old_marked_via, new_marked_via,
        reason, changed_by, os_user, client_host
    ) VALUES (
        COALESCE(:NEW.attendance_id, :OLD.attendance_id),
        COALESCE(:NEW.session_id,    :OLD.session_id),
        COALESCE(:NEW.student_id,    :OLD.student_id),
        v_action,
        :OLD.status, :NEW.status,
        :OLD.marked_via, :NEW.marked_via,
        attendance_pkg.g_change_reason,
        SYS_CONTEXT('USERENV', 'SESSION_USER'),
        SYS_CONTEXT('USERENV', 'OS_USER'),
        SYS_CONTEXT('USERENV', 'HOST')
    );
END trg_attendance_audit;
/

-- Audit rows are append-only: block edits and deletes.
CREATE OR REPLACE TRIGGER trg_attendance_audit_readonly
    BEFORE UPDATE OR DELETE ON attendance_audit
BEGIN
    RAISE_APPLICATION_ERROR(-20100, 'attendance_audit is append-only');
END trg_attendance_audit_readonly;
/
