#!/bin/sh
7z x Bosphorus_1920x1080_120fps_420_8bit_YUV_RAW.7z -aoa
7z x Beauty_3840x2160_120fps_420_10bit_YUV_RAW.7z -aoa
tar -xf openapv-1.1.1.0.tar.gz
cd openapv-1.1.1.0
cmake -DCMAKE_BUILD_TYPE=Release -S . -B build
cmake --build build
echo $? > ~/install-exit-status
cd ~
cat << 'EOF' > openapv
#!/bin/sh
LOG_FILE=${LOG_FILE:-"$PWD/openapv.log"}
NUMA_GROUPS=
if command -v numactl >/dev/null 2>&1 && command -v lscpu >/dev/null 2>&1; then
    NUMA_GROUPS=$(lscpu -p=CPU,CORE,SOCKET,NODE 2>/dev/null |
        awk -F, '$1 !~ /^#/ && $4 ~ /^[0-9]+$/ { key=$4 "," $3 "," $2; if (!seen[key]++) print $4, $1 }' |
        sort -n -k1,1 -k2,2 |
        awk '
            $1 != node {
                if (node != "" && count > 0) print node ":" cpus
                node = $1
                cpus = ""
                count = 0
            }
            {
                cpus = cpus (count ? "," : "") $2
                count++
                if (count == 16) {
                    print node ":" cpus
                    cpus = ""
                    count = 0
                }
            }
            END {
                if (count > 0) print node ":" cpus
            }')
fi
NUMA_GROUP_COUNT=$(printf '%s\n' "$NUMA_GROUPS" | awk 'NF {count++} END {print count + 0}')

if [ "$NUMA_GROUP_COUNT" -gt 0 ]; then
    : > "$LOG_FILE"
    : > "$LOG_FILE.numa-speeds"
    group_id=0
    for group in $NUMA_GROUPS; do
        node=${group%%:*}
        cpus=${group#*:}
        threads=$(printf '%s\n' "$cpus" | awk -F, '{print NF}')
        node_log="$LOG_FILE.$node.$group_id.txt"
        node_status_file="$LOG_FILE.test-exit-status.$node.$group_id.txt"
        output_file="out.$node.$group_id.apv"
        rm -f "$node_status_file" "$output_file"
        (
            if numactl --physcpubind="$cpus" --membind="$node" true >/dev/null 2>&1; then
                numactl --physcpubind="$cpus" --membind="$node" ./openapv-1.1.1.0/build/bin/oapv_app_enc "$@" --threads "$threads" -o "$output_file" > "$node_log" 2>&1
            else
                echo "Warning: memory binding to NUMA node $node is unavailable; using CPU binding only" > "$node_log"
                numactl --physcpubind="$cpus" ./openapv-1.1.1.0/build/bin/oapv_app_enc "$@" --threads "$threads" -o "$output_file" >> "$node_log" 2>&1
            fi
            node_status=$?
            printf '%s\n' "$node_status" > "$node_status_file"
            rm -f "$output_file"
        ) &
        group_id=$((group_id + 1))
    done
    wait

    test_status=0
    group_id=0
    for group in $NUMA_GROUPS; do
        node=${group%%:*}
        node_log="$LOG_FILE.$node.$group_id.txt"
        node_status_file="$LOG_FILE.test-exit-status.$node.$group_id.txt"
        if [ -r "$node_status_file" ]; then
            node_status=$(cat "$node_status_file")
        else
            node_status=1
        fi
        if [ "$node_status" != 0 ]; then
            test_status=1
        fi
        if [ -r "$node_log" ]; then
            awk '!/^Average encoding speed[[:space:]]*=/' "$node_log" >> "$LOG_FILE"
            awk '/^Average encoding speed[[:space:]]*=/ {print $5}' "$node_log" >> "$LOG_FILE.numa-speeds"
        else
            test_status=1
        fi
        group_id=$((group_id + 1))
    done
    if ! awk -v expected="$NUMA_GROUP_COUNT" 'NF {fps += $1; count++} END {if (count != expected || fps <= 0) exit 1; printf "Average encoding speed            = %.3f frames/sec\n", fps}' "$LOG_FILE.numa-speeds" >> "$LOG_FILE"; then
        echo "Error: unable to aggregate encoding speed from all NUMA groups" >> "$LOG_FILE"
        test_status=1
    fi
    echo "$test_status" > ~/test-exit-status
    group_id=0
    for group in $NUMA_GROUPS; do
        node=${group%%:*}
        rm -f "$LOG_FILE.$node.$group_id.txt" "$LOG_FILE.test-exit-status.$node.$group_id.txt" "out.$node.$group_id.apv"
        group_id=$((group_id + 1))
    done
    rm -f "$LOG_FILE.numa-speeds"
else
    ./openapv-1.1.1.0/build/bin/oapv_app_enc "$@" -o out.apv > "$LOG_FILE" 2>&1
    echo $? > ~/test-exit-status
    rm -f out.apv
fi
EOF
chmod +x openapv 
