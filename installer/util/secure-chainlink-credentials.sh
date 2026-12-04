#!/bin/bash
# Make the Chainlink admin credential files private without locking the node out.
#
# The official smartcontract/chainlink image runs as uid/gid 1497 and reads
# /chainlink/.api through `chainlink admin login --file /chainlink/.api`. The
# 644 setup-chainlink.sh used to write therefore let every local user read the
# node's admin email and password, while a blanket 600 root:root locks the
# unprivileged container out. Handing the file to the container's uid and
# keeping 600 (or, without root, its group and 640) is the narrowest mode that
# still admits the node. config.toml is deliberately not touched: the node
# rewrites it and it has to stay 644.
#
# Usage: secure-chainlink-credentials.sh <file>...
# Exit:  0 when every existing file was secured, 1 when a chmod failed.
set -u

CONTAINER_UID="${VERDIKTA_CHAINLINK_UID:-1497}"
status=0

for file in "$@"; do
    [ -e "$file" ] || continue
    if chown "$CONTAINER_UID:$CONTAINER_UID" "$file" 2>/dev/null; then
        # Owned by the container: nobody else can read it.
        chmod 600 "$file" || status=1
    elif chgrp "$CONTAINER_UID" "$file" 2>/dev/null; then
        # Root kept ownership but the container still reads through the group.
        chmod 640 "$file" || status=1
    else
        chmod 640 "$file" || status=1
        echo "warning: cannot give $file to uid/gid $CONTAINER_UID (run as root);" \
             "the Chainlink container may not be able to read it" >&2
    fi
done

exit "$status"
