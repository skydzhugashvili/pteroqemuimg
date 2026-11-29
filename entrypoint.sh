#!/bin/bash
# Standard Pterodactyl yolk entrypoint
cd /home/container || exit 1
INTERNAL_IP=$(ip route get 1 2>/dev/null | awk '{print $(NF-2); exit}')
export INTERNAL_IP

# Replace {{VAR}} with ${VAR} in the startup command
MODIFIED_STARTUP=$(echo -e "${STARTUP}" | sed -e 's/{{/${/g' -e 's/}}/}/g')
echo -e "\033[1m\033[33mcontainer@pterodactyl~ \033[0m${MODIFIED_STARTUP}"

# shellcheck disable=SC2086
eval exec ${MODIFIED_STARTUP}
