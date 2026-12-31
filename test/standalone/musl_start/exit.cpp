// Each object registers its destructor when the program calls the function for the first time.

extern "C" void add_call(char name);

struct Second {
    ~Second() { add_call('b'); }
};

struct First {
    ~First() {
        add_call('a');
        static Second second;
    }
};

extern "C" void use_static_object() {
    static First first;
}
