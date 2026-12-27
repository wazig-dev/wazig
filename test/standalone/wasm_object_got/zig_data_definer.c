__attribute__((weak)) int selected_data = 1;

struct Holder {
    int *pointer;
};

__attribute__((weak)) struct Holder selected_holder = {&selected_data};

int read_definer(void) {
    return selected_data;
}

int read_pointer(void) {
    return *selected_holder.pointer;
}
