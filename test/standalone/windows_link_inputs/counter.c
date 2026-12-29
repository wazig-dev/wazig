static _Thread_local int number = 3;

int count(void) { return ++number; }
