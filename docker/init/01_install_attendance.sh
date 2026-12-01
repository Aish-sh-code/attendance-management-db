#!/bin/bash
# Runs once, on first container start (gvenzl/oracle-free init hook).
set -euo pipefail
cd /opt/attendance
echo "Installing attendance schema into FREEPDB1 ..."
sqlplus -s -l "${APP_USER}/${APP_USER_PASSWORD}@//localhost:1521/FREEPDB1" @install.sql Y < /dev/null
echo "Running test suite ..."
sqlplus -s -l "${APP_USER}/${APP_USER_PASSWORD}@//localhost:1521/FREEPDB1" @tests/test_attendance.sql < /dev/null
