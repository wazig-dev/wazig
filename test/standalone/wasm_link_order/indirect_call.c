// There is no function that the pointer could stand for, but the module needs a table.
int call(int (*function)(void)) { return function(); }
