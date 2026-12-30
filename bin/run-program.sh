#!/usr/bin/env sh

# Synopsis:
# Run the program that bin/build-program.sh built, once.

# Arguments:
# $1: path to the folder that holds the built program

# The caller sets INTEROP_CALLS and INTEROP_REPLIES to the paths of two named
# pipes, and the program's library uses them.

# Output:
# The program's output, error output and exit code.
# If INTEROP_CALLS is set, each line of main.lfe that runs is also sent on the
# calls pipe as @line_started, and each variable it binds as @variable_changed.
# If the program crashes, the error is also sent as @error_raised, with an
# @error_frame_added for each frame in main.lfe.
# The program's prints go on the calls pipe as @stdout_written, in place of the
# output.

# Example:
# INTEROP_CALLS=/tmp/calls INTEROP_REPLIES=/tmp/replies ./bin/run-program.sh path/to/program/folder/

if [ -z "$1" ]; then
    echo "usage: ./bin/run-program.sh path/to/program/folder/" >&2
    exit 1
fi

# The program inherits this open end of the calls pipe, so a caller that reads
# the pipe until it closes also reads the program's calls.
# If the traced build of main.lfe failed, the program runs untraced.
if [ -n "${INTEROP_CALLS:-}" ]; then
    exec 9> "${INTEROP_CALLS}"
    if [ -f "$1/build/worlds/untraced" ]; then
        printf '@launched\ttests.results_per_test\ttests.task_ids\tprograms.stdout\tprograms.structured_errors\tprograms.stdout_per_line\n' >&9
    else
        printf '@launched\ttests.results_per_test\ttests.task_ids\tprograms.stdout\tprograms.structured_errors\tprograms.executed_lines\tprograms.stdout_per_line\n' >&9
    fi
fi

root_dir=$(realpath "$(dirname "$0")/..")
cd "$1" || exit 1

if [ ! -f build/ebin/main.beam ]; then
    echo "build/ebin/main.beam is missing. Build the program with bin/build-program.sh first." >&2
    exit 1
fi

# A program that crashes would otherwise spend its time writing erl_crash.dump.
export ERL_CRASH_DUMP_SECONDS=0

# worlds_errors runs the program through worlds_stdout, which gives it a group
# leader that sends each print, then through worlds_trace, which opens the
# calls pipe for the line events and runs main:main/0. If the program crashes,
# worlds_errors sends the error.
exec erl -noinput -pa "${root_dir}/_build/default/lib/lfe/ebin" -pa build/ebin -pa "${root_dir}/program/ebin" -s worlds_errors main -s init stop
