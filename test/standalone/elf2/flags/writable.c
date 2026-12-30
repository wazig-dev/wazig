// Compiled with `-fPIC`.

int numbers[] = {1, 20};

__attribute__((section("pointers"), used)) static int *const pointer = &numbers[1];
__attribute__((section("zeros"), used)) static int zero = 5;
__attribute__((section("without_flags"), used)) static int *const other_pointer = &numbers[1];

__attribute__((section("code"))) int functionInCode(void) {
    return 7;
}