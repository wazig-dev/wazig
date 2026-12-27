#pragma once

#include <stdint.h>

inline int shared_value = 41;

struct Base {
    virtual int value() const {
        return shared_value;
    }
    virtual ~Base() = default;
};

struct Error {
    int value;
};
