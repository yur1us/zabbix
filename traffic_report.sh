#!/bin/bash

# --- LOGGING ---
START_TIME=$(date +%s)

log() {
#    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1"
}

log "Script started"

# --- CONFIGURATION ---
ZABBIX_BASE="http://****"
API_URL="http://********/api_jsonrpc.php"
API_TOKEN="******"
EMAIL_TO="**********"
#export TZ="Europe/Chisinau"

# Credentials for downloading graphs
USER_NAME="***"
USER_PASS="*********"

# Temporary file for report
REPORT_FILE=$(mktemp /tmp/zbx_report.XXXXXX)

call_api() {
    local data="$1"
    curl -s -X POST -H "Content-Type: application/json-rpc" \
         -H "Authorization: Bearer $API_TOKEN" -d "$data" "$API_URL"
}

# 1. GET LIST OF PROBLEMS FOR THE LAST 24 HOURS
TIME_FILTER=$(($(date +%s) - 86400))

DATA_TRIGGER='{
    "jsonrpc": "2.0",
    "method": "event.get",
    "params": {
        "source": 0,
        "object": 0,
        "value": 1,
        "search": {
            "name": "Traffic exceeded 60%"
        },
        "time_from": '$TIME_FILTER',
        "sortfield": ["clock"],
        "sortorder": "DESC"
    },
    "id": 1
}'

PROBLEMS_JSON=$(call_api "$DATA_TRIGGER")
PROBLEM_COUNT=$(echo "$PROBLEMS_JSON" | jq '.result | length')
log "Found $PROBLEM_COUNT problems in the last 24 hours"

# Session authentication (once before loop)
log "Authenticating to Zabbix..."
COOKIE_FILE=$(mktemp /tmp/zbx_cookie.XXXXXX)
curl -s -c "$COOKIE_FILE" --data-urlencode "name=${USER_NAME}" --data-urlencode "password=${USER_PASS}" --data "enter=Sign+in" "$ZABBIX_BASE/index.php" > /dev/null
log "Authentication completed"

# 2. PROCESSING LOOP
log "Processing problems..."
PROCESSED_COUNT=0

while read -r PROBLEM; do
    if [[ -z "$PROBLEM" || "$PROBLEM" == "null" ]]; then continue; fi

    EVENT_NAME=$(echo "$PROBLEM" | jq -r '.name // empty')
    OBJECT_ID=$(echo "$PROBLEM" | jq -r '.objectid // empty')
    CLOCK=$(echo "$PROBLEM" | jq -r '.clock // empty')

    if [[ -z "$CLOCK" ]]; then continue; fi

    IFACE=$(echo "$EVENT_NAME" | grep -oP '(GigabitEthernet|Ethernet|port-channel)[0-9/.]+' | head -n 1)

    HOST_DATA=$(call_api "{\"jsonrpc\":\"2.0\",\"method\":\"trigger.get\",\"params\":{\"triggerids\":\"$OBJECT_ID\",\"selectHosts\":[\"hostid\",\"name\"]},\"id\":2}")
    HOST_ID=$(echo "$HOST_DATA" | jq -r '.result[0].hosts[0].hostid // empty')
    HOST_NAME=$(echo "$HOST_DATA" | jq -r '.result[0].hosts[0].name // empty')

    if [[ -z "$HOST_ID" ]]; then continue; fi

    GRAPH_DATA=$(call_api "{\"jsonrpc\":\"2.0\",\"method\":\"graph.get\",\"params\":{\"hostids\":\"$HOST_ID\",\"search\":{\"name\":\"$IFACE\"}},\"id\":3}")
    GRAPH_ID=$(echo "$GRAPH_DATA" | jq -r '.result[0].graphid // empty')

    if [[ -n "$GRAPH_ID" ]]; then
        TEMP_IMG=$(mktemp /tmp/zbx_img.XXXXXX.png)

        # Graph time range: previous day 00:00 to current day 00:00
        FROM_DATE=$(date -d "yesterday 00:00:00" "+%Y-%m-%d+%H:%M:%S" | sed 's/:/%3A/g')
        TO_DATE=$(date -d "today 00:00:00" "+%Y-%m-%d+%H:%M:%S" | sed 's/:/%3A/g')

        GRAPH_URL="${ZABBIX_BASE}/chart2.php?graphid=$GRAPH_ID&from=$FROM_DATE&to=$TO_DATE&profileIdx=web.graphs.filter&profileIdx2=$GRAPH_ID&width=900&height=200"
        # Download image (using the same dimensions as in img tag)
        curl -s -b "$COOKIE_FILE" "$GRAPH_URL" -o "$TEMP_IMG"
        if [[ -s "$TEMP_IMG" ]]; then
            B64_IMG=$(base64 -w 0 "$TEMP_IMG")

            INCIDENT_BLOCK="
            <div style='margin-bottom:50px; border-bottom:2px solid #333; padding-bottom:30px; max-width:920px;'>
                <div style='display:flex; justify-content:space-between; align-items:center; margin-bottom:15px;'>
                    <h2 style='margin:0; color:#fff;'>$HOST_NAME - $IFACE</h2>
                    <a href='$GRAPH_URL' style='background:#4af; color:#000; padding:8px 20px; text-decoration:none; font-weight:bold; border-radius:4px; font-size:14px;'>GRAPH</a>
                </div>
                <p style='font-size:16px; margin:10px 0;'>Trigger: <b style='color:#f66;'>$EVENT_NAME</b></p>
                <div style='padding:5px; border:1px solid #555;'>
                    <img src=\"data:image/png;base64,${B64_IMG}\" style=\"width:900px; height:200px; display:block;\" />
                </div>
                <p style='font-size:18px; color:#888; margin-top:20px;'>Time of the incident: $(date -d "@$CLOCK" '+%Y-%m-%d %H:%M:%S')</p>
            </div>"

            echo "$INCIDENT_BLOCK" >> "$REPORT_FILE"
            ((PROCESSED_COUNT++))
            log "Processed: $HOST_NAME - $IFACE"
        fi
        rm "$TEMP_IMG" 2>/dev/null
    fi
done < <(echo "$PROBLEMS_JSON" | jq -c '.result[]')

log "Processing completed. Total processed: $PROCESSED_COUNT"

# 3. SEND EMAIL
log "Preparing to send email..."
if [[ -s "$REPORT_FILE" ]]; then
    FINAL_HTML=$(cat "$REPORT_FILE")
    {
        echo "To: $EMAIL_TO"
        echo "Subject: Daily Report - Traffic exceeded 60%"
        echo "MIME-Version: 1.0"
        echo "Content-Type: text/html; charset=utf-8"
        echo
        echo "<html><body style='background:#1a1a1b; color:#eee; font-family:sans-serif; padding:20px;'>"
        echo "<div style='max-width:900px; width:95%; margin: 20px 0; background:#222; padding:40px; border:1px solid #444; border-radius:12px;'>"
        echo "$FINAL_HTML"
        echo "</div></body></html>"
    } | msmtp ${EMAIL_TO//,/ }
    log "Email sent to: $EMAIL_TO"
else
    log "No problems to report, email not sent"
fi

rm "$REPORT_FILE" "$COOKIE_FILE" 2>/dev/null

# 4. COMPLETION
END_TIME=$(date +%s)
EXECUTION_TIME=$((END_TIME - START_TIME))
log "Script completed successfully. Execution time: ${EXECUTION_TIME} seconds"
