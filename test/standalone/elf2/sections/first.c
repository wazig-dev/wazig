struct entry { unsigned long long id; char value; };

__attribute__((section("entries"), used)) static const struct entry entry = {1, 1};
__attribute__((section("counters"), used)) static int counter = 10;
// Only the start of the array needs this alignment.
__attribute__((section("aligned"), used, aligned(64))) static const unsigned aligned_number = 1000;
// What comes next in this section needs a larger alignment.
__attribute__((section("mixed"), used)) static const char byte = 1;