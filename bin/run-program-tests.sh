#!/usr/bin/env sh

# Synopsis:
# Test bin/build-program.sh and bin/run-program.sh by building the programs in
# program-tests/ and running them with a stand-in for the caller on the other
# end of the two named pipes.

# Output:
# Outputs what differs from the expected calls, output and exit codes.

# Example:
# ./bin/run-program-tests.sh

exit_code=0
work_dir=$(mktemp -d) || exit 1
trap 'rm -rf -- "${work_dir}"' EXIT

# Copies a program's folder to a place the build can write to, and builds it.
# $1: program folder
build_program() {
    rm -rf "${work_dir}/program"
    cp -r "$1" "${work_dir}/program"
    bin/build-program.sh "${work_dir}/program" > "${work_dir}/build-output" 2>&1
    build_exit_code=$?
}

# Builds a program with a reader on the calls pipe, and keeps every line it reads.
# $1: program folder
build_program_with_pipe() {
    rm -rf "${work_dir}/program" "${work_dir}/calls"
    cp -r "$1" "${work_dir}/program"
    mkfifo "${work_dir}/calls"
    cat "${work_dir}/calls" > "${work_dir}/build-calls" &
    INTEROP_CALLS="${work_dir}/calls" bin/build-program.sh "${work_dir}/program" > "${work_dir}/build-output" 2>&1
    build_exit_code=$?
    wait
}

# Runs the built program, records each call as name:line, and answers each one.
# It keeps each error event whole, in the order they came.
# The program can move twice, and the test chooses the reply to turn_left.
# $1: reply to turn_left
run_program() {
    rm -f "${work_dir}/calls" "${work_dir}/replies"
    mkfifo "${work_dir}/calls" "${work_dir}/replies"
    : > "${work_dir}/received"
    : > "${work_dir}/errors"

    INTEROP_CALLS="${work_dir}/calls" INTEROP_REPLIES="${work_dir}/replies" \
        bin/run-program.sh "${work_dir}/program" > "${work_dir}/output" 2> "${work_dir}/error-output" &
    program=$!

    # A program that never opens the pipes would leave these opens waiting, so they run in the background.
    (
        exec 3< "${work_dir}/calls" 4> "${work_dir}/replies"
        moves=0
        while IFS="$(printf '\t')" read -r name line <&3; do
            case "${name}" in
                @error_*) printf '%s\t%s\n' "${name}" "${line}" >> "${work_dir}/errors" ;;
                # printf, because echo in some shells turns the escaped \n of a print into a new line.
                *) printf '%s:%s\n' "${name}" "${line}" >> "${work_dir}/received" ;;
            esac
            case "${name}" in @*) continue ;; esac
            case "${name}" in
                can_move)
                    if [ "${moves}" -lt 2 ]; then printf 'ok\ttrue\n' >&4; else printf 'ok\tfalse\n' >&4; fi
                    ;;
                move)
                    moves=$((moves + 1))
                    printf 'ok\n' >&4
                    ;;
                turn_left) printf '%b\n' "$1" >&4 ;;
                *) printf 'ok\n' >&4 ;;
            esac
        done
    ) &
    caller=$!

    wait "${program}"
    program_exit_code=$?
    kill "${caller}" 2> /dev/null
    wait "${caller}" 2> /dev/null
    received=$(tr '\n' ' ' < "${work_dir}/received")
    output=$(tr '\n' ' ' < "${work_dir}/output")
    errors=$(cat "${work_dir}/errors")
}

check() {
    if [ "$2" != "$3" ]; then
        echo "$1: expected '$3', got '$2'"
        exit_code=1
    fi
}

launched="$(printf '@launched:tests.results_per_test\ttests.task_ids\tprograms.stdout\tprograms.structured_errors\tprograms.executed_lines\tprograms.stdout_per_line')"
# Each line of main.lfe that runs comes before the calls it makes, and each
# print arrives on the calls pipe with its line.
expected_calls="${launched} program_started:0 @line_started:5 $(printf '@stdout_written:5\tStarting\\n') @line_started:6 @line_started:11 can_move:11 @line_started:12 @line_started:13 move:13 @line_started:14 @line_started:11 can_move:11 @line_started:12 @line_started:13 move:13 @line_started:14 @line_started:11 can_move:11 @line_started:15 @line_started:7 turn_left:7 "

echo "maze: one build, then three runs of it"
build_program program-tests/maze
check "maze: build exit code" "${build_exit_code}" 0
check "maze: build output" "$(cat "${work_dir}/build-output")" ""
# The runs below would fail if they needed the code, because only the built files are left.
rm -r "${work_dir}"/program/*.lfe "${work_dir}/program/preprocess.escript" "${work_dir}/program/build/src"

run_program 'ok'
check "maze, ok: calls" "${received}" "${expected_calls}@line_started:8 $(printf '@stdout_written:8\tFinished\\n') "
check "maze, ok: output" "${output}" ""
check "maze, ok: exit code" "${program_exit_code}" 0

run_program 'done'
check "maze, done: calls" "${received}" "${expected_calls}"
check "maze, done: output" "${output}" ""
check "maze, done: exit code" "${program_exit_code}" 0

run_program 'error\tYou walked into a wall'
check "maze, error: calls" "${received}" "${expected_calls}"
check "maze, error: output" "${output}" ""
check "maze, error: exit code" "${program_exit_code}" 1

echo "does-not-compile: the build fails and names the line"
build_program program-tests/does-not-compile
check "does-not-compile: build exit code" "${build_exit_code}" 1
if ! grep -q '^main.lfe:4:' "${work_dir}/build-output"; then
    echo "does-not-compile: the build's output doesn't name line 4"
    cat "${work_dir}/build-output"
    exit_code=1
fi

echo "does-not-compile: the build sends the error, on the line that names the missing function"
build_program_with_pipe program-tests/does-not-compile
check "does-not-compile: build exit code with a pipe" "${build_exit_code}" 1
check "does-not-compile: build calls" "$(cat "${work_dir}/build-calls")" "$(printf '@launched\ttests.results_per_test\ttests.task_ids\tprograms.stdout\tprograms.structured_errors\tprograms.executed_lines\tprograms.stdout_per_line\n@error_raised\tcompile\t6\tundefined_function\tfunction missing-function/0 undefined\tfile\tmain.lfe\traw\tmain.lfe:6: function missing-function/0 undefined')"

echo "does-not-compile: a run of a program that was never built"
run_program 'ok'
check "does-not-compile: run exit code" "${program_exit_code}" 1
check "does-not-compile: calls" "${received}" ""

echo "variables: each binding and each parameter is sent with its line"
build_program program-tests/variables
check "variables: build exit code" "${build_exit_code}" 0
run_program 'ok'
check "variables: calls" "${received}" "$(printf '%s ' "${launched}" program_started:0 @line_started:5 \
    "$(printf '@variable_changed:9\tcount\t0')" @line_started:10 can_move:10 @line_started:11 move:11 \
    "$(printf '@variable_changed:9\tcount\t1')" @line_started:10 can_move:10 @line_started:11 move:11 \
    "$(printf '@variable_changed:9\tcount\t2')" @line_started:10 can_move:10 @line_started:12 \
    "$(printf '@variable_changed:5\tsteps\t2')" @line_started:6 turn_left:6 \
    @line_started:7 @line_started:14 "$(printf '@variable_changed:14\tname\t"maze"')")"

echo "crashes: the run sends the error with a frame for each call"
build_program program-tests/crashes
check "crashes: build exit code" "${build_exit_code}" 0
run_program 'ok'
check "crashes: exit code" "${program_exit_code}" 1
check "crashes: output" "${output}" ""
check "crashes: errors" "${errors}" "$(printf '%s\n' \
    '@error_raised	runtime	14	badmatch	no match of value #(3 3)	file	main.lfe	raw	exception error: no match of value #(3 3)\n  in main:check/1 (main.lfe, line 14)\n  in main:count/1 (main.lfe, line 10)\n  in main:main/0 (main.lfe, line 6)' \
    '@error_frame_added	14	main.lfe	main:check/1' \
    '@error_frame_added	10	main.lfe	main:count/1' \
    '@error_frame_added	6	main.lfe	main:main/0')"
if ! grep -q 'in main:count/1' "${work_dir}/error-output"; then
    echo "crashes: the error output doesn't show the crash"
    cat "${work_dir}/error-output"
    exit_code=1
fi

echo "prints: each print is sent with its line"
build_program program-tests/prints
check "prints: build exit code" "${build_exit_code}" 0
run_program 'ok'
# The prints inside the macro take the line that holds the macro.
check "prints: calls" "$(grep -v -e '^@line_started' -e '^@variable_changed' "${work_dir}/received" | tr '\n' ' ')" "$(printf '%s ' "${launched}" program_started:0 \
    "$(printf '@stdout_written:8\titem 1\\n')" "$(printf '@stdout_written:8\titem 2\\n')" \
    "$(printf '@stdout_written:9\ttwice\\n')" "$(printf '@stdout_written:9\ttwice\\n')" \
    move:10 "$(printf '@stdout_written:13\tdone\\n')")"
check "prints: output" "${output}" ""

if [ ${exit_code} -eq 0 ]; then
    echo "run-program tests passed"
fi

exit ${exit_code}
