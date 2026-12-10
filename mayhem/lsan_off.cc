// Leaks are not the bug class this integration fuzzes for; ASan's memory-safety checks and
// UBSan stay fully on. Linked into the sanitized jakt binary (SPEC 6.2 item 15).
extern "C" int __lsan_is_turned_off() { return 1; }
