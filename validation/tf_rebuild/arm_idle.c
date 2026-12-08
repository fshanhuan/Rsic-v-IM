/* Build this as a standalone Cortex-A9 application in Vitis.
 * Select ps7_cortexa9_0 and the board-specific platform/BSP.
 * This is not the application executed by the soft RISC-V CPU.
 */
#include "xil_printf.h"

int main(void)
{
    xil_printf("ARM handoff reached; PL contains the RISC-V SoC.\r\n");
    for (;;) {
        __asm__ volatile ("wfi");
    }
    return 0;
}
