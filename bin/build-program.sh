#!/usr/bin/env sh

# Synopsis:
# Build the program in a folder once, so bin/run-program.sh can run it any number of times.

# Arguments:
# $1: path to the folder that holds the program, with main.lfe as its entry file

# Output:
# The compiler's errors and warnings on the error output, and its exit code.
# The built program is left in the folder's build/ folder.

# Example:
# ./bin/build-program.sh path/to/program/folder/

if [ -z "$1" ]; then
    echo "usage: ./bin/build-program.sh path/to/program/folder/" >&2
    exit 1
fi

if [ -n "${INTEROP_CALLS:-}" ]; then
    printf '@launched\ttests.results_per_test\ttests.task_ids\tprograms.stdout\n' > "${INTEROP_CALLS}"
fi

root_dir=$(realpath "$(dirname "$0")/..")
program_dir=$(realpath "${1%/}") || exit 1
build_dir="${program_dir}/build"

# The compiler finds LFE, and so does an escript, through this.
export ERL_LIBS="${root_dir}/_build/default/lib"

# The program is built from a copy of its modules, so the folder's own files stay as they were written.
rm -rf "${build_dir}"
mkdir -p "${build_dir}/src" "${build_dir}/ebin" || exit 1
cp "${program_dir}"/*.lfe "${build_dir}/src/" || exit 1

# LFE gives a function no way to learn the line it was called from.
# A library that needs the line can put preprocess.escript in the folder.
# It gets the path of the copy of the code and changes the copy before it is compiled.
if [ -f "${program_dir}/preprocess.escript" ]; then
    escript "${program_dir}/preprocess.escript" "${build_dir}/src" >&2 || exit 1
fi

cd "${build_dir}/src" || exit 1

# Compiles every module, and goes on after one fails so that every error is shown.
erl -noinput -eval '
    Results = [lfe_comp:file(File, [report, {outdir, "../ebin"}])
               || File <- lists:sort(filelib:wildcard("*.lfe"))],
    Built = lists:all(fun(Result) -> is_tuple(Result) andalso element(1, Result) =:= ok end, Results),
    halt(case Built of true -> 0; false -> 1 end).' >&2
