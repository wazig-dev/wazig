#include "section_item.h"
#include <stdio.h>

ITEM(one, 1);
ITEM(two, 2);

extern const struct item __start_items[], __stop_items[];
extern const struct item __start_no_items[] __attribute__((weak));

int main(void) {
    printf("items ");
    for (const struct item *item = __start_items; item < __stop_items; item++) printf("%d", item->value);
    puts(__start_no_items ? " and more" : "");
    return 0;
}
