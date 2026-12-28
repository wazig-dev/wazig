// Every constructor adds a digit. LLVM must not evaluate them at compile time.
extern volatile int trace;

int who(void);
void use_second(void);
