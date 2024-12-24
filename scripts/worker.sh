#!/bin/bash

export QUEUE=${QUEUE:-default}
export KOHA_INSTANCE=${KOHA_INSTANCE:-koha}

echo "[WORKER ($QUEUE)] Startup"
# Create new user and group.
username="${KOHA_INSTANCE}-koha"
if getent passwd "${KOHA_INSTANCE}" > /dev/null; then
    echo "User ${username} already exists."
else
    adduser --no-create-home --disabled-password \
        --gecos "Koha instance $username" \
        --home "/var/lib/koha/${KOHA_INSTANCE}" \
        --quiet "$username"
    echo "[WORKER ($QUEUE)] User ${username} created"
fi

echo "[WORKER ($QUEUE)] Starting worker"
koha-shell ${KOHA_INSTANCE} -c \
        "/usr/share/koha/bin/workers/background_jobs_worker.pl \
            --queue ${QUEUE}"
