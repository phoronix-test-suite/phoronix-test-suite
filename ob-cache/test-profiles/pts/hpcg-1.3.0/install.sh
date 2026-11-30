#!/bin/sh
tar -zxvf hpcg-3.1.tar.gz
cd hpcg-3.1
# Under Intel MPI environment switch back to it
if [ -n "$I_MPI_ROOT" ] && [ -x "$I_MPI_ROOT/bin/mpicxx" ]; then
    export PATH=$I_MPI_ROOT/bin:$PATH
fi
echo "Using mpicxx at: $(which mpicxx)"
make arch=Linux_MPI
echo $? > ~/install-exit-status
cd ~
cat << 'EOF' > hpcg
#!/bin/sh
# Standalone HPCG benchmark variables
if [ -z "$NUM_CPU_PHYSICAL_CORES" ]; then
    NUM_CPU_PHYSICAL_CORES=$(lscpu -b -p=CORE,SOCKET 2>/dev/null | awk -F, '$1 !~ /^#/ && NF >= 2 { cores[$1 "," $2] = 1 } END { for (core in cores) count++; if (count) print count }')
    NUM_CPU_PHYSICAL_CORES=${NUM_CPU_PHYSICAL_CORES:-$(getconf _NPROCESSORS_ONLN 2>/dev/null)}
    NUM_CPU_PHYSICAL_CORES=${NUM_CPU_PHYSICAL_CORES:-1}
fi
LOG_FILE=${LOG_FILE:-"$PWD/hpcg.log"}
cd hpcg-3.1/bin/
rm -f HPCG-Benchmark*.txt
# Under Intel MPI environment switch back to it
if [ -n "$I_MPI_ROOT" ] && [ -x "$I_MPI_ROOT/bin/mpirun" ]; then
    export PATH=$I_MPI_ROOT/bin:$PATH
fi
# Ensure OpenMPI is in the PATH
# RHEL systems default install path for OpenMPI is /usr/lib64/openmpi/bin and it is not in $PATH
# PTS overrides the default OpenMPI path for the build only
if ! command -v mpirun >/dev/null 2>&1 && [ -x /usr/lib64/openmpi/bin/mpirun ]; then
    export PATH=/usr/lib64/openmpi/bin:$PATH
fi
# Set OpenMPI environment variables for running as root and handling errors
export OMPI_ALLOW_RUN_AS_ROOT=1
export OMPI_ALLOW_RUN_AS_ROOT_CONFIRM=1
export OMPI_MCA_orte_abort_on_non_zero_status=1
export UCX_TLS=${UCX_TLS:-sm,self}
# Enable OpenMPI's memory hooks to integrate with UCX for better stability
export OMPI_MCA_opal_common_ucx_opal_mem_hooks=1
# Set Intel MPI environment variables for shared memory and process placement
export I_MPI_FABRICS=shm
export I_MPI_HYDRA_BOOTSTRAP=fork
echo "HPCG Benchmark Log" > "$LOG_FILE"
echo "Using mpirun at: $(which mpirun)" | tee -a "$LOG_FILE" 
(
    mpi_launcher_version=$(mpirun --version 2>&1)
    # Check if OpenMPI 5.0 reports a help file indicating a schizo build and adjust version accordingly
	case "$mpi_launcher_version" in
        *"help-schizo-ompi.txt"*)
            if command -v ompi_info >/dev/null 2>&1; then
                mpi_launcher_version=$(ompi_info --version 2>&1)
            fi
            ;;
    esac
    mpi_binary_libraries=$(ldd ./xhpcg 2>&1)
    case "$mpi_launcher_version" in
        *"Open MPI"*) mpi_launcher=OpenMPI ;;
        *"Intel(R) MPI"*|*"Intel MPI"*|*"MPICH"*|*"HYDRA build details"*) mpi_launcher=MPICH ;;
        *) mpi_launcher=unknown ;;
    esac
    case "$mpi_binary_libraries" in
        *libopen-pal*|*libopen-rte*|*/openmpi/*) mpi_binary=OpenMPI ;;
        *libmpich*|*/mpich/*) mpi_binary=MPICH ;;
        *)
            mpi_library_path=$(printf '%s\n' "$mpi_binary_libraries" | awk '$1 == "libmpi.so" || $1 ~ /^libmpi\.so\./ { if ($2 == "=>") { print $3; exit } }')
            case "$mpi_library_path" in
                */intel/*|*/intelmpi/*|*/impi/*|*/oneapi/mpi/*|*libmpich*|*/mpich/*) mpi_binary=MPICH ;;
                *) mpi_binary=unknown ;;
            esac
            if [ -n "$I_MPI_ROOT" ]; then
                case "$mpi_library_path" in
                    "$I_MPI_ROOT"/*) mpi_binary=MPICH ;;
                esac
            fi
            ;;
    esac
    if [ "$mpi_launcher" = unknown ] || [ "$mpi_binary" = unknown ]; then
        echo "Error: unable to verify MPI compatibility (launcher: $mpi_launcher_version; linked library: $mpi_library_path)" >> "$LOG_FILE"
        exit 1
    fi
    if [ "$mpi_launcher" != "$mpi_binary" ]; then
        echo "Error: $mpi_launcher launcher is incompatible with $mpi_binary-linked xhpcg" >> "$LOG_FILE"
        exit 1
    fi
    required_files=$((1024 + 4 * NUM_CPU_PHYSICAL_CORES))
    soft_files=$(ulimit -Sn)
    hard_files=$(ulimit -Hn)
    if [ "$soft_files" != unlimited ] && [ "$soft_files" -lt "$required_files" ]; then
        if [ "$hard_files" != unlimited ] && [ "$hard_files" -lt "$required_files" ]; then
            echo "Warning: open-file hard limit $hard_files is below the recommended $required_files" >> "$LOG_FILE"
            required_files=$hard_files
        fi
        ulimit -Sn "$required_files" || echo "Warning: could not raise the open-file limit" >> "$LOG_FILE"
    fi
    echo "mpirun -np $NUM_CPU_PHYSICAL_CORES ./xhpcg $@ | tee -a $LOG_FILE" 
    mpirun -np "$NUM_CPU_PHYSICAL_CORES" ./xhpcg "$@" 2>&1 | tee -a "$LOG_FILE"
    mpi_status=$?
    cat HPCG-Benchmark*.txt >> "$LOG_FILE"
    # Check the log file that HPCG reported correct number of distributed processes
    if ! grep -Fq "Machine Summary::Distributed Processes=$NUM_CPU_PHYSICAL_CORES" "$LOG_FILE"; then
        echo "Error: HPCG did not report the correct number of distributed processes; failing HPCG test" >> "$LOG_FILE"
        echo "Actual: $(grep -F "Machine Summary::Distributed Processes=" "$LOG_FILE")" >> "$LOG_FILE"
        echo "Expected: Machine Summary::Distributed Processes=$NUM_CPU_PHYSICAL_CORES" >> "$LOG_FILE"
        mpi_status=1
    fi
    exit "$mpi_status"
) 
echo $? > ~/test-exit-status
EOF
chmod +x hpcg
