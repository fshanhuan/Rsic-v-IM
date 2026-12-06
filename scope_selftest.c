/* No serial dependency. LED bits encode progress through the real RISC-V path. */
#define REG(i) (*(volatile unsigned *)(0x10000000u+4u*(i)))
static unsigned rd(unsigned i){(void)REG(i);return REG(i);}
static void fail(unsigned code){REG(4)=0x40u|code;for(;;)__asm__ volatile("nop");}
int main(void){
    unsigned leds=0,frames=0,index=0;
    unsigned demo=rd(60)&1u;
    REG(38)=1;REG(43)=0x8000;REG(44)=3; /* enable + clear rising trigger */
    REG(44)=1;
    for(;;){
        unsigned bank=rd(33)&1u;
        for(unsigned col=0;col<800;col++){
            unsigned timeout=0;
            while(!(rd(36)&4u)){if(++timeout>200000u)fail(1);}
            unsigned raw=rd(35)&0xffffu;
            if(demo && raw!=((index&128u)?0xc000u:0x4000u))fail(2);
            REG(38)=5;index++;leds|=1;
            /* XADC raw is 12-bit left aligned. Display coordinates must be <600. */
            unsigned y=568u-(((raw>>4)*536u)>>12);
            REG(32)=(y<<20)|(y<<10)|col;
        }
        REG(42)=1;
        unsigned guard=0;
        while((rd(33)&1u)==bank){if(++guard>200000u)fail(3);}
        leds|=8;
        if(rd(50)){
            unsigned mn=rd(47),mx=rd(48),mean=rd(49);
            if(mn>mean || mean>mx)fail(4);
            if(demo && (mn!=0x4000 || mx!=0xc000 || mean!=0x8000))fail(5);
            leds|=2;
        }
        if(rd(46))leds|=4;
        unsigned diag=rd(60);
        if((diag&10u)==10u)leds|=16;
        if(diag&4u)fail(6); /* sampled FIFO overflow is a failed run */
        frames++;
        REG(4)=leds|((frames&8u)?32u:0u);
    }
}
