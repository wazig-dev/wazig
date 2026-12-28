int variable = 7;
const int constant = 8;
__attribute__((visibility("hidden"))) int zero;

__attribute__((export_name("zero_address"))) int *zero_address(void) { return &zero; }
