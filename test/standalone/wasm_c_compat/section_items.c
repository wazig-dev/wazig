#include "section_item.h"

ITEM(three, 3);
__attribute__((section("items.other"), used, aligned(16))) static const char not_an_item[16] = {9};
ITEM(four, 4);
