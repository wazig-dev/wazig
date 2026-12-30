/* The program is linked with this library, but it may not know the one that defines the function. */
int weak_function(void);

int needsDefinitions(void) {
    return weak_function();
}