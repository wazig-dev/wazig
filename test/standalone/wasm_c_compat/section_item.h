struct item {
    int value;
    long long other;
};

#define ITEM(name, value) \
    __attribute__((section("items"), used)) static const struct item name = {value, 0}
