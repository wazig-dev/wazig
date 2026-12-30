__attribute__((section("numbers"), used)) static const unsigned number = 1;
__attribute__((section("numbers"), used)) static const unsigned same_number = 1;
__attribute__((section("variables"), used)) static unsigned variable = 1;

extern unsigned constructed;

__attribute__((constructor)) static void construct(void) {
    constructed += 1;
}

void increment(void) {
    variable += 1;
}