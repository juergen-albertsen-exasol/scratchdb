//! Test library `no_entry.sdbx`: a shared library that exports one
//! unrelated C function and neither a build id nor the scratchdb entry
//! point. Built without the `scratchdb-extension` wrapper.

export fn unrelated(x: c_int) c_int {
    return x + 1;
}
