#define _GNU_SOURCE
#include <complex.h>
#include <float.h>
#include <limits.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>

static int failures;

#define CHECK(condition) \
    do { \
        if (!(condition)) { \
            printf("line %d: %s\n", __LINE__, #condition); \
            failures++; \
        } \
    } while (0)

// The compiler doesn't know the result.
static double number(double value) {
    volatile double result = value;
    return result;
}

static long double wide(long double value) {
    volatile long double result = value;
    return result;
}

#define CHECK_NEAR(value, expected, epsilon) CHECK(fabsl((value) - (expected)) <= 2 * (epsilon) * fabsl(expected))

int main(void) {
    CHECK_NEAR(pow(number(1.1), 500), 4.9698419673124675375e+20, DBL_EPSILON);
    CHECK_NEAR(pow(number(0.9999999), 1e9), 3.7200575714936368288e-44, DBL_EPSILON);
    CHECK_NEAR(pow(number(1e-5), 30.5), 3.1622776601683872219e-153, DBL_EPSILON);
    CHECK(pow(number(-2), 3) == -8 && pow(number(-2), -1074) == 0x1p-1074 && isnan(pow(number(-2), 0.5)));
    CHECK(pow(number(-0.0), -3) == -INFINITY && pow(number(-INFINITY), 3) == -INFINITY && pow(number(NAN), 0) == 1);
    CHECK_NEAR(sinh(number(0.75)), 0.8223167319358299807, DBL_EPSILON);
    CHECK(sinh(number(709.078125)) == 0x1.fa2cfcff49ed0p+1021);
    CHECK_NEAR(asinh(number(1e10)), 23.71899811050040215, DBL_EPSILON);
    CHECK_NEAR(acosh(number(1.5)), 0.962423650119206895, DBL_EPSILON);
    CHECK_NEAR(tgamma(number(5.5)), 52.342777784553520181, DBL_EPSILON);
    CHECK_NEAR(tgamma(number(-5.5)), 0.010912654781909862987, DBL_EPSILON);
    CHECK_NEAR(jn(3, number(0.5)), 0.0025637299945872440754, DBL_EPSILON);
    CHECK_NEAR(jn(-5, number(20)), -0.15116976798239497461, 4 * DBL_EPSILON);
    CHECK_NEAR(jn(40, number(30)), 3.6120236088965853089e-4, 4 * DBL_EPSILON);
    CHECK_NEAR(jn(7, number(0x1p-25)), 3.2367581686500616794e-59, DBL_EPSILON);
    CHECK_NEAR(yn(2, number(3)), -0.16040039348492372968, DBL_EPSILON);
    CHECK_NEAR(coshf(number(1.5)), 2.352409615, FLT_EPSILON);
    CHECK_NEAR(coshf(number(50)), 2.592352764e+21, FLT_EPSILON);
    CHECK_NEAR(jnf(3, number(0.5)), 2.563729995e-3, 4 * FLT_EPSILON);
    CHECK(lround(number(2.5)) == 3 && llround(number(-0.5)) == -1 && llround(number(1e300)) == LLONG_MAX);
    CHECK(ldexp(number(0), 5000) == 0 && ldexp(number(0x1.8p-1000), -74) == 0x1p-1073 && ldexp(number(0x1p-1000), -75) == 0);

    CHECK_NEAR(expl(wide(0.75)), 2.117000016612674668545369819837095610134L, LDBL_EPSILON);
    CHECK_NEAR(expm1l(wide(0x1p-40)), 9.094947017733418282213157017234997920852e-13L, LDBL_EPSILON);
    CHECK_NEAR(exp2l(wide(0.75)), 1.68179283050742908606225095246642979008L, LDBL_EPSILON);
    CHECK_NEAR(logl(wide(0.75)), -0.2876820724517809274392190059938274315035L, LDBL_EPSILON);
    CHECK_NEAR(log1pl(wide(0.75)), 0.5596157879354226862708885005268265934861L, LDBL_EPSILON);
    CHECK_NEAR(sinhl(wide(30.5)), 8.809508975677815706080492352087541457136e+12L, 2 * LDBL_EPSILON);
    CHECK_NEAR(coshl(wide(0.5)), 1.127625965206380785226225161402672012548L, 2 * LDBL_EPSILON);
    CHECK_NEAR(tanhl(wide(0.75)), 0.6351489523872873192144343573124964950925L, 2 * LDBL_EPSILON);
    CHECK_NEAR(asinhl(wide(0.75)), 0.6931471805599453094172321214581765680755L, 2 * LDBL_EPSILON);
    CHECK_NEAR(acoshl(wide(1.25)), 0.6931471805599453094172321214581765680755L, 2 * LDBL_EPSILON);
    CHECK_NEAR(atanhl(wide(0.25)), 0.2554128118829953416027570481518309674391L, 2 * LDBL_EPSILON);
    CHECK_NEAR(sinl(wide(0.75)), 0.6816387600233341667332419527798939353384L, LDBL_EPSILON);
    CHECK_NEAR(atan2l(wide(2), -1), 2.034443935795702735445577923100965844127L, LDBL_EPSILON / 2);
    CHECK_NEAR(powl(wide(1.5), 2.25L), 2.490034319325723582919778115240746209246L, LDBL_EPSILON);
    CHECK_NEAR(powl(wide(0.75), -30000), 1.452440161138602666413899771990172985668e+3748L, LDBL_EPSILON);
    CHECK(powl(wide(-2), -16493) == -0x1p-16493L && powl(wide(5), 48) == 0xaf298d050e4395d69670b12b7f41p0L);
    CHECK(powl(wide(-0.0L), -3) == -INFINITY && powl(wide(1), NAN) == 1 && isnan(powl(wide(-2), 0.5L)));
    CHECK_NEAR(exp10l(wide(0.75)), 5.623413251903490803949510397764812314683L, LDBL_EPSILON);
    CHECK(exp10l(wide(48)) == 1e48L && exp10l(wide(4933)) == INFINITY && exp10l(wide(-INFINITY)) == 0);
    CHECK_NEAR(erfl(wide(0.5)), 0.5204998778130465376827466538919645287365L, LDBL_EPSILON);
    CHECK(erfl(wide(LDBL_TRUE_MIN)) == LDBL_TRUE_MIN && erfl(wide(-INFINITY)) == -1);
    CHECK_NEAR(erfcl(wide(1)), 0.1572992070502851306587793649173907407039L, LDBL_EPSILON);
    CHECK_NEAR(erfcl(wide(100)), 6.405961424921732039021339148586394148214e-4346L, LDBL_EPSILON);
    CHECK_NEAR(lgammal(wide(1 + 0x1p-40L)), -5.249745890076017814837817174241475433141e-13L, LDBL_EPSILON);
    CHECK_NEAR(lgammal(wide(0x1p-16440L)), 11395.33964840550088681929607677242277916L, LDBL_EPSILON);
    CHECK_NEAR(lgammal(wide(-20.5)), -42.70719597482576043008219136099269271635L, LDBL_EPSILON);
    CHECK(signgam == -1 && lgammal(wide(2)) == 0 && signgam == 1 && lgammal(wide(-3)) == INFINITY);
    CHECK_NEAR(tgammal(wide(5.5)), 52.34277778455352018114900849241819367949L, LDBL_EPSILON);
    CHECK_NEAR(tgammal(wide(-20.5)), -2.834656574391334871400423280259611986468e-19L, LDBL_EPSILON);
    CHECK_NEAR(tgammal(wide(1500.5)), 1.242348955202808989953875867714538747368e+4113L, LDBL_EPSILON);
    CHECK(tgammal(wide(-0x1p-16383L)) == -0x1p+16383L && isnan(tgammal(wide(-3))) && tgammal(wide(1756)) == INFINITY);
    int quotient;
    CHECK(remquol(wide(1e30L), 3.5L, &quotient) == 1 && (quotient & 7) == 2 && remainderl(wide(1e30L), 3.5L) == 1);
    CHECK(strtold("9.730319455846299943854425015094498595639e-4963", NULL) == 1503 * LDBL_TRUE_MIN);
    CHECK(strtold("-9.71276267915703766638665843734147e-4966", NULL) == -2 * LDBL_TRUE_MIN);
    CHECK(strtold("0x80000001.8p-16495", NULL) == 1073741825 * LDBL_TRUE_MIN);

    double complex z = CMPLX(number(1), 0.5);
    double complex exp_z = cexp(z), sqrt_z = csqrt(z), tanh_z = ctanh(z);
    CHECK_NEAR(creal(exp_z), 2.38551673095913557603694115075693165603, DBL_EPSILON);
    CHECK_NEAR(cimag(exp_z), 1.303213729686995509272256581361882068175, DBL_EPSILON);
    CHECK_NEAR(creal(sqrt_z), 1.029085513635746125160990523790225210619, DBL_EPSILON);
    CHECK_NEAR(cimag(sqrt_z), 0.2429341358783228390914319379472662810962, DBL_EPSILON);
    CHECK_NEAR(creal(tanh_z), 0.8429662048457832287487677910592887409487, DBL_EPSILON);
    CHECK_NEAR(cimag(tanh_z), 0.1955773100659339993481687559339998486814, DBL_EPSILON);
    long double complex wide_z = CMPLXL(wide(1), 0.1L);
    CHECK(cimagl(conjl(wide_z)) == -0.1L && cabsl(CMPLXL(wide(3), 4)) == 5);
    CHECK_NEAR(cimagl(clogl(wide_z)), 0.09966865249116202737844611987802059024327L, 2 * LDBL_EPSILON);
    wide_z = CMPLXL(wide(0.75), 0.25L);
    CHECK_NEAR(creall(catanl(wide_z)), 0.6629088318340162325296196052142378155922L, 4 * LDBL_EPSILON);
    CHECK_NEAR(cimagl(catanl(wide_z)), 0.1589971916799991743647610360070187815733L, 4 * LDBL_EPSILON);
    CHECK_NEAR(creall(casinl(wide_z)), 0.7853981633974483096156608458198757210493L, DBL_EPSILON);
    CHECK_NEAR(cimagl(casinl(wide_z)), 0.3465735902799726547086160607290882840378L, DBL_EPSILON);
    CHECK(signbit(cimag(cproj(CMPLX(number(INFINITY), -1)))));

    if (failures != 0) return 1;
    puts("ok");
    return 0;
}
