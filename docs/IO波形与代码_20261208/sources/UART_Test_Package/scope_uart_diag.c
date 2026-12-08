/* RV32IM PL-UART diagnostic firmware. Separate from the accepted self-tests.
 * c: capture 800 consecutive samples, update internal renderer, STOP sampling,
 * then transmit the buffered frame. No claim of continuous acquisition.
 * p: ping; s: status; e: raw echo until ESC; h: help. No floating point/libc.
 */
#define R(i) (*(volatile unsigned *)(0x10000000u+4u*(i)))
#define N 800u
static unsigned samples[N], sequence;
static unsigned rd(unsigned i){ (void)R(i); return R(i); }
static unsigned cycles(void){unsigned v; __asm__ volatile("csrr %0, mcycle":"=r"(v));return v;}
static unsigned retired(void){unsigned v; __asm__ volatile("csrr %0, minstret":"=r"(v));return v;}
static void tx(unsigned c){while(rd(1)&1u){} R(0)=c&255u;}
static void text(const char *s){while(*s)tx((unsigned char)*s++);}
static void num(unsigned v){char b[10];unsigned n=0;do{b[n++]=(char)('0'+v%10u);v/=10u;}while(v);while(n)tx(b[--n]);}
static void field(unsigned v){tx(',');num(v);}
static void line(void){text("\r\n");}
static int rx(void){if(!(rd(3)&1u))return -1;unsigned c=rd(2)&255u;R(6)=1;return (int)c;}
static void help(void){text("SCOPE_UART_V1 READY 115200 8N1\r\n");text("p=PING s=STATUS c=CAPTURE800 e=ECHO(ESC exits) h=HELP\r\n");text("SW0 source latched at reset; 1=external, 0=digital demo.\r\n");}
static void status(void){
 text("STATUS,mode,");text((rd(60)&1u)?"DEMO":"EXTERNAL");
 text(",diag");field(rd(60));text(",samples");field(rd(40));
 text(",fifo");field(rd(37));text(",adc_status");field(rd(36));
 text(",commit_count");field(rd(61));text(",trigger_count");field(rd(46));line();
}
static void capture(void){
 unsigned min=4095,max=0,sum=0,peak=0,ovf=0,bank=rd(33)&1u;
 /* Disable, drain previous frame, then start a fresh acquisition. */
 R(38)=0;for(unsigned k=0;rd(36)&4u;k++){if(k>4096){text("ERROR,FIFO_DRAIN\r\n");return;}R(38)=4;}
 R(43)=0x8000;R(44)=3;R(44)=1;R(38)=3;
 unsigned t0=cycles(),i0=retired();
 for(unsigned i=0;i<N;i++){
  unsigned guard=0,st;
  do{st=rd(36);if(st&2u)ovf=1;if(++guard>200000u){R(38)=0;text("ERROR,ADC_TIMEOUT\r\n");return;}}while(!(st&4u));
  unsigned level=rd(37);if(level>peak)peak=level;
  unsigned raw=rd(35)&65535u,v=raw>>4;R(38)=5;samples[i]=v;
  if(v<min)min=v;if(v>max)max=v;sum+=v;
  unsigned y=568u-((v*536u)>>12);R(32)=(y<<20)|(y<<10)|i;
 }
 unsigned dt=cycles()-t0,di=retired()-i0;
 R(38)=0;if(rd(36)&2u)ovf=1;R(42)=1;
 unsigned guard=0;while((rd(33)&1u)==bank && ++guard<1000000u){}
 unsigned ack=((rd(33)&1u)!=bank);
 R(4)=ovf?0x40u:0x1fu;
 text("BEGIN");field(++sequence);field(N);field(20000);field((rd(60)&1u)?1:0);line();
 for(unsigned i=0;i<N;i++){text("D");field(i);field(samples[i]);line();}
 text("END");field(min);field(max);field(sum/N);field(dt);field(di);field(peak);field(ovf);field(ack);line();
 /* Sampling stays stopped while idle: UART transmission cannot sustain 20kS/s. */
}
int main(void){
 R(38)=0;R(4)=1;help();
 for(;;){int c=rx();if(c<0)continue;
  if(c=='p')text("PONG\r\n");
  else if(c=='h'||c=='?')help();
  else if(c=='s')status();
  else if(c=='c')capture();
  else if(c=='e'){text("ECHO_READY (ESC exits)\r\n");for(;;){int b=rx();if(b<0)continue;if(b==27)break;tx((unsigned)b);}text("\r\nECHO_END\r\n");}
  else if(c!='\r'&&c!='\n')text("UNKNOWN (send h)\r\n");
 }
}
