#!/bin/bash
set -e

echo "Verifying SQL extension versions..."
mismatches=()

while read -r name expected_version; do
    # Modules and plugins have no SQL extension.
    if [[ "$name" == "auto_explain" || "$name" == "auth_delay" || "$name" == "wal2json" ]]; then
        so_path=$(find /usr/lib/postgresql -name "${name}.so" 2>/dev/null)
        if [[ -z "$so_path" ]]; then
            mismatches+=("Module '${name}' not found (.so missing)")
        fi
        continue
    fi

    if [[ "$name" != "@SECURITY_LIB@" ]]; then
        actual_version=$(psql -tAc "SELECT default_version FROM pg_available_extensions WHERE name='${name}';" 2>/dev/null | xargs)
        if [ -z "$actual_version" ]; then
            mismatches+=("Extension '${name}' not found (expected ${expected_version})")
        elif [ "$actual_version" != "$expected_version" ]; then
            mismatches+=("Extension '${name}': expected ${expected_version}, found ${actual_version}")
        fi
    else
        echo "Skipping SQL version check for ${name}"
    fi
done < /usr/local/share/extensions-versions.txt

if [ ${#mismatches[@]} -gt 0 ]; then
    echo "Version mismatches detected:"
    for mismatch in "${mismatches[@]}"; do
        echo "  - $mismatch"
    done
    exit 1
else
    echo "All extension versions match expected values."
fi
