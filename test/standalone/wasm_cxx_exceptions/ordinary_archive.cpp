extern void might_throw();

extern "C" int ordinary_archive() {
  try {
    might_throw();
    return 0;
  } catch (...) {
    return 1;
  }
}
