threadlocal var number: i32 = 3;

export fn next() i32 {
    number += 1;
    return number;
}
