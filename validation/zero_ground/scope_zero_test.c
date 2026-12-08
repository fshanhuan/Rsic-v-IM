/* Ground-input screening, not an ADC calibration or precision certification.
 * 12-bit unsigned XADC codes, 1 V nominal full scale. Upper-only bounds because
 * unipolar conversion clips negative offset/noise at zero.
 */
#define REG(i) (*(volatile unsigned *)(0x10000000u + 4u*(i)))
#define WINDOW 256u
#define WARMUP 256u
#define REQUIRED_WINDOWS 4u
#define MEAN_LIMIT 16u
#define PEAK_LIMIT 64u
#define SPAN_LIMIT 48u
static unsigned rd(unsigned i) { (void)REG(i); return REG(i); }
static void fail(unsigned code) {
    REG(4)=0x40u|code;
    for (;;) __asm__ volatile("nop");
}
static unsigned sample(void) {
    unsigned timeout=0;
    for (;;) {
        unsigned st=rd(36);
        if(st&2u) fail(6);
        if(st&4u) break;
        if(++timeout>200000u) fail(1);
    }
    unsigned v=(rd(35)>>4)&4095u;
    REG(38)=5;
    return v;
}
int main(void) {
    unsigned windows=0;
    /* Brief startup marker for the simulation scoreboard; not a human LED test. */
    REG(4)=0x5fu;
    if(rd(60)&1u) fail(2); /* must use the physical ADC, never the demo source */
    REG(4)=0;
    REG(38)=3; /* enable and clear pre-test overflow */
    /* Drain the old queue before settling samples. Sampling remains enabled. */
    for(unsigned i=0;rd(36)&4u;i++) {
        if(i>4096u) fail(6);
        REG(38)=5;
    }
    for(unsigned i=0;i<WARMUP;i++) (void)sample();
    for (;;) {
        unsigned mn=4095u,mx=0,sum=0;
        for(unsigned i=0;i<WINDOW;i++) {
            unsigned v=sample();
            sum+=v;
            if(v<mn)mn=v;
            if(v>mx)mx=v;
        }
        unsigned mean=sum>>8, span=mx-mn;
        REG(4)=1; /* a full window has actually been read */
        if(mean>MEAN_LIMIT)fail(3);
        REG(4)=3;
        if(mx>PEAK_LIMIT)fail(4);
        REG(4)=7;
        if(span>SPAN_LIMIT)fail(5);
        if(rd(36)&2u)fail(6);
        windows++;
        REG(4)=15u|((windows>=REQUIRED_WINDOWS)?16u:0u)|((windows&8u)?32u:0u);
    }
}
