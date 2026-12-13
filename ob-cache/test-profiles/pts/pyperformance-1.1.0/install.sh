#!/bin/sh
# Adding out-of-the-box root support
if [ "$(id -u)" -eq 0 ]; then
    if ! python3 -c 'import venv' || ! python3 -m venv ~/pts; then
        echo "Error: Python virtual environment support is unavailable or environment creation failed" >&2
        echo 1 > ~/install-exit-status
        exit 1
    fi
    . ~/pts/bin/activate
    if ! python3 -c 'import sys; sys.exit(0 if sys.prefix != sys.base_prefix else 1)'; then
        echo "Error: root must run this installer with Python from a virtual environment" >&2
        echo "Error: failed to create a virtual environment" >&2
        echo 1 > ~/install-exit-status
        exit 1
    fi
else
    export USER_ARG="--user"
fi
pip3 install $USER_ARG --ignore-installed pyperf==2.10.0 psutil==7.1.0 packaging==26.0 pyperformance==1.14
install_status=$?
# Fix asyncio websockets benchmark to use an available port for multicore execution
if [ "$install_status" -eq 0 ]; then
    package_location=$(pip3 show pyperformance | sed -n 's/^Location: //p')
    #package_location=$(python3 -c 'from pathlib import Path; import pyperformance; print(Path(pyperformance.__file__).parent.parent)' 2>/dev/null)
    benchmark_file="$package_location/pyperformance/data-files/benchmarks/bm_asyncio_websockets/run_benchmark.py"
    if [ -z "$package_location" ] || [ ! -f "$benchmark_file" ] || ! sed -i \
        -e 's@serve(handler, "", 8001):@serve(handler, "127.0.0.1", 0) as server:@' \
        -e 's@connect("ws://localhost:8001")@connect(f"ws://127.0.0.1:{server.sockets[0].getsockname()[1]}")@' \
        "$benchmark_file" || ! grep -Fq 'serve(handler, "127.0.0.1", 0) as server:' "$benchmark_file" || ! { grep -Fq 'ws://127.0.0.1:{server.sockets[0].getsockname()[1]}' "$benchmark_file" || { grep -Fq 'port = server.sockets[0].getsockname()[1]' "$benchmark_file" && grep -Fq 'ws://127.0.0.1:{port}' "$benchmark_file"; }; }; then
        echo "Error: could not configure the WebSocket benchmark to use an available port" >&2
        install_status=1
    fi
fi
# Configure asyncio TCP benchmark to use an available port for multicore execution
if [ "$install_status" -eq 0 ]; then
    benchmark_file="$package_location/pyperformance/data-files/benchmarks/bm_asyncio_tcp/run_benchmark.py"
    if [ ! -f "$benchmark_file" ] || ! sed -i \
        -e "s@start_server(handle_echo, '127.0.0.1', 8882, ssl=server_context)@start_server(handle_echo, '127.0.0.1', 0, ssl=server_context)@" \
        -e "s@open_connection('127.0.0.1', 8882, ssl=client_context)@open_connection('127.0.0.1', server.sockets[0].getsockname()[1], ssl=client_context)@" \
        "$benchmark_file" || ! grep -Fq "start_server(handle_echo, '127.0.0.1', 0, ssl=server_context)" "$benchmark_file" || ! grep -Fq "open_connection('127.0.0.1', server.sockets[0].getsockname()[1], ssl=client_context)" "$benchmark_file"; then
        echo "Error: could not configure the TCP benchmark to use an available port" >&2
        install_status=1
    fi
fi
# Configure Sphinx benchmark to use isolated build directories for multicore execution
if [ "$install_status" -eq 0 ]; then
    benchmark_file="$package_location/pyperformance/data-files/benchmarks/bm_sphinx/run_benchmark.py"
    if [ ! -f "$benchmark_file" ]; then
        install_status=1
    elif ! grep -Fq 'BUILD_ROOT = DOC_ROOT / f"build-{os.getpid()}"' "$benchmark_file"; then
        if ! sed -i \
            -e '/^DOC_ROOT = /a\BUILD_ROOT = DOC_ROOT / f"build-{os.getpid()}"' \
            -e 's@DOC_ROOT / "build"@BUILD_ROOT@g' \
            -e 's@doc_root / "build"@BUILD_ROOT@g' \
            "$benchmark_file"; then
            install_status=1
        fi
    fi
    if [ "$install_status" -eq 0 ] && ! grep -Fq 'BUILD_ROOT / "doctrees"' "$benchmark_file"; then
        install_status=1
    fi
    if [ "$install_status" -ne 0 ]; then
        echo "Error: could not isolate Sphinx benchmark build directories" >&2
    fi
fi
echo "$install_status" > ~/install-exit-status

if [ "$(id -u)" -eq 0 ]; then
    python3 -c 'import sysconfig; print(sysconfig.get_path("scripts") + "/pyperformance")' > pyperformance-command
else
    printf '\n' > pyperformance-command
fi

# Generate the pyperformance wrapper script to run benchmarks
cat << 'EOF' > pyperformance
#!/bin/sh
export LOG_FILE=${LOG_FILE:-`pwd`/pyperformance.log}
tasks_per_second() {
    awk '
        /^Mean \+\- std dev:/ { value=$5; unit=$6 }
        END {
            if (value <= 0) exit 1
            if (unit == "ns") seconds = value / 1000000000
            else if (unit == "us") seconds = value / 1000000
            else if (unit == "ms") seconds = value / 1000
            else if (unit == "s" || unit == "sec" || unit == "seconds") seconds = value
            else exit 1
            if (seconds <= 0) exit 1
            printf "%.3f\n", 1 / seconds
        }' "$1"
}

MULTICORE=${3:-0}
BENCHMARK=${2-""}

CPU_COUNT=$NUM_CPU_CORES
# Cap the number of instances for certain benchmarks when running in multicore mode, Just check that they scale
# tornado_http: Creation rate of TCP connections exceeds the rate at which TIME_WAIT sockets expire
# pathlib: 1105 temporary filesystem nodes per instance
if { [ "$BENCHMARK" = tornado_http ] || [ "$BENCHMARK" = pathlib ]; }; then
    CPU_COUNT=2
fi

worker_home=~
if [ "$(id -u)" -eq 0 ]; then
    # source "$worker_home/pts/bin/activate"
    pyperformance_command=${pyperformance_command:-"$worker_home/pts/bin/pyperformance"}
else
    pyperformance_command=${pyperformance_command:-"$worker_home/.local/bin/pyperformance"}
fi
# Recreate the pyperformance virtual environment for the specified Python version and benchmark requirements
"$pyperformance_command" venv recreate $1 $2 --inherit-environ=HTTP_PROXY,HTTPS_PROXY,ALL_PROXY,NO_PROXY,http_proxy,https_proxy,all_proxy,no_proxy,PIP_PROXY > "$LOG_FILE"
worker_venv=$(HOME="$worker_home" "$pyperformance_command" venv show | sed -n 's/^Virtual environment path: \([^ ]*\).*/\1/p')
worker_python="$worker_venv/bin/python"
if [ ! -x "$worker_python" ]; then
    echo "Error: cannot find pyperformance venv interpreter at $worker_python" >> "$LOG_FILE"
    echo 1 > ~/test-exit-status
    exit 1
fi

# Replicate packages required by pyperformance 1.14 in venv
# This will allow concurrent execution of pyperformance benchmarks later
"$worker_python" -m pip install --upgrade pip >> "$LOG_FILE"
"$worker_python" -m pip install pyperf==2.10.0 psutil==7.1.0 packaging==26.0 >> "$LOG_FILE"

if [ "$MULTICORE" -eq 1 ] && [ "$CPU_COUNT" -gt 1 ]; then
    rates_file="$LOG_FILE.tasks-per-second"
    : > "$rates_file"
    test_status=0
    selected_log=0
    for cpu in $(seq 0 "$((CPU_COUNT - 1))"); do
        worker_log="$LOG_FILE.cpu-$cpu"
        worker_status="$LOG_FILE.status-$cpu"
        worker_json="$LOG_FILE.cpu-$cpu.json"

        rm -f "$worker_log" "$worker_status" "$worker_json"
        (
            worker_status_value=$?
            if [ "$worker_status_value" -eq 0 ]; then
                cd "$worker_home" || worker_status_value=$?
            fi
            if [ "$worker_status_value" -eq 0 ]; then
                # Running every instance with full CPU mask lets the OS handle the load balancing
                # This command will fail if the pyperformance virtual environment is not current
                PIP_NO_INDEX=1 HOME="$worker_home" "$pyperformance_command" run -r $1 $2 --inherit-environ=PIP_NO_INDEX,HTTP_PROXY,HTTPS_PROXY,ALL_PROXY,NO_PROXY,http_proxy,https_proxy,all_proxy,no_proxy,PIP_PROXY -o "$worker_json" >> "$worker_log" 2>&1
                worker_status_value=$?
            fi
            echo "$worker_status_value" > "$worker_status"
        ) &
    done
    wait
    for cpu in $(seq 0 "$((CPU_COUNT - 1))"); do
        worker_log="$LOG_FILE.cpu-$cpu"
        worker_status="$LOG_FILE.status-$cpu"
        worker_json="$LOG_FILE.cpu-$cpu.json"
        if [ -r "$worker_status" ] && [ "$(cat "$worker_status")" -eq 0 ]; then
            worker_rate=$(tasks_per_second "$worker_log")
            if [ -n "$worker_rate" ]; then
                printf '%s\n' "$worker_rate" >> "$rates_file"
            else
                test_status=1
                echo "Error: could not convert worker CPU $cpu result to tasks/second" >> "$LOG_FILE"
            fi
            if [ "$selected_log" -eq 0 ]; then
                cat "$worker_log" >> "$LOG_FILE"
                selected_log=1
            fi
        else
            test_status=1
            worker_exit_status=$(cat "$worker_status" 2>/dev/null) || worker_exit_status=missing
            echo "Error: pyperformance worker $cpu failed (exit status: $worker_exit_status); details: $worker_log" >> "$LOG_FILE"
            continue
        fi
        rm -f "$worker_log" "$worker_status" "$worker_json"
    done
    if [ -s "$rates_file" ]; then
        aggregate_rate=$(awk '{total += $1} END {printf "%.3f", total}' "$rates_file")
        echo "Throughput: $aggregate_rate tasks/second" >> "$LOG_FILE"
    else
        echo "Error: no worker produced a parseable benchmark result" >> "$LOG_FILE"
        test_status=1
    fi
    echo "Completed pyperformance workers: $CPU_COUNT" >> "$LOG_FILE"
    if [ "$selected_log" -eq 0 ]; then
        echo "Error: no pyperformance worker completed successfully" >> "$LOG_FILE"
        test_status=1
    fi
    rm -f "$rates_file"
    run_status=$test_status
else
    echo HOME="$worker_home" "$pyperformance_command" run -r $1 $2 
    # This command will fail if the pyperformance virtual environment is not current
    # PIP_NO_INDEX is duplicated here to make sure the commands used for default and multicore execution are consistent
    PIP_NO_INDEX=1 HOME="$worker_home" "$pyperformance_command" run -r $1 $2 --inherit-environ=PIP_NO_INDEX,HTTP_PROXY,HTTPS_PROXY,ALL_PROXY,NO_PROXY,http_proxy,https_proxy,all_proxy,no_proxy,PIP_PROXY -o "$worker_json" >> "$LOG_FILE" 2>&1
    run_status=$?
    worker_rate=$(tasks_per_second "$LOG_FILE")
    if [ -n "$worker_rate" ]; then
        echo "Throughput: $worker_rate tasks/second" >> "$LOG_FILE"
    else
        echo "Error: could not convert pyperformance result to tasks/second" >> "$LOG_FILE"
        run_status=1
    fi
fi
echo "$run_status" > ~/test-exit-status
EOF
chmod +x pyperformance
