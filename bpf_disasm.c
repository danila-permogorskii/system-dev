#include <stdint.h>
#include <stdio.h>

// Masks to extract fields
#define BPF_CLASS(code) ((code) & 0x07)
#define BPF_SIZE(code) ((code) & 0x18)
#define BPF_MODE(code) ((code) & 0xe0)
#define BPF_OP(code) ((code) & 0xf0)
#define BPF_SRC(code) ((code) & 0x08)
#define BPF_RVAL(code) ((code) & 0x18)

// Class values
#define BPF_LD 0x00
#define BPF_LDX 0x01
#define BPF_ST 0x02
#define BPF_STX 0x03
#define BPF_ALU 0x04
#define BPF_JMP 0x05
#define BPF_RET 0x06
#define BPF_MISC 0x07

// Size values
#define BPF_W   0x00
#define BPF_H   0x08
#define BPF_B   0x10
#define BPF_DW  0x18

// Mode values
#define BPF_IMM 0x00
#define BPF_ABS 0x20
#define BPF_IND 0x40
#define BPF_MEM 0x60
#define BPF_LEN 0x80
#define BPF_MSH 0xa0

// jmp fields
#define BPF_JA  0x00
#define BPF_JEQ 0x10
#define BPF_JGT 0x20
#define BPF_JGE 0x30
#define BPF_JSET 0x40

// alu fields
#define BPF_ADD 0x00
#define BPF_SUB 0x10
#define BPF_MUL 0x20
#define BPF_DIV 0x30
#define BPF_OR  0x40
#define BPF_AND 0x50
#define BPF_LSH 0x60
#define BPF_RSH 0x70
#define BPF_NEG 0x80
#define BPF_MOD 0x90
#define BPF_XOR 0xa0

// Source values
#define BPF_K   0x00
#define BPF_X   0x08
#define BPF_A   0x10 // return accumulator A




struct sock_filter {
    uint16_t code;  // 16-bit unsigned
    uint8_t jt;
    uint8_t jf;
    uint32_t k;
};

void disasm_one(struct sock_filter *insn, int idx) {
    uint8_t class = BPF_CLASS(insn->code);
    uint8_t size = BPF_SIZE(insn->code);
    uint8_t mode = BPF_MODE(insn->code);

    printf("%04d: ", idx);

    if (class == BPF_LD) {
        // Determine mnemonic: ld, ldh, or ldb
        if (size == BPF_W) {
            printf("ld ");
        } else if (size == BPF_H) {
            printf("ldh ");
        } else if (size == BPF_B) {
            printf("ldb ");
        }

        // Determine operand based on mode
        if (mode == BPF_ABS) {
            printf("[%u]", insn->k);
        } else if (mode == BPF_IMM) {
            printf("#0x%x", insn->k);
        } else if (mode == BPF_IND) {
            printf("[x+%u]", insn->k);
        } else if (mode == BPF_MEM) {
            printf("M[%u]", insn->k);
        } else if (mode == BPF_LEN) {
            printf("len");
        } else if (mode == BPF_MSH) {
            printf("4*([%u]&0xf)", insn->k);
        }

        printf("\n");
    } else if (class == BPF_JMP) {
        uint8_t op = BPF_OP(insn->code);
        uint8_t src = BPF_SRC(insn->code);

        uint32_t t = idx + 1 + insn->jt;
        uint32_t f = idx + 1 + insn->jf;

        // Determine mnemonic
        switch (op) {
            case BPF_JA:
                printf("jmp %u", insn->k);
                break;

            case BPF_JEQ:
                if (src == BPF_K)
                    printf("jeq #0x%x, %d, %d", insn->k, t, f);
                else
                    printf("jeq x, %d, %d", t, f);
                break;

            case BPF_JGT:
                if (src == BPF_K)
                    printf("jgt #0x%x, %d, %d", insn->k, t, f);
                else
                    printf("jgt x, %d, %d", t, f);
                break;

            case BPF_JSET:
                if (src == BPF_K)
                    printf("jset #0x%x, %d, %d", insn->k, t, f);
                else
                    printf("jset x, %d, %d", t, f);
                break;

            default:
                printf("??? (jmp op=0x%02x", op);
                return;
        }

    } else if (class == BPF_ALU) {
        uint8_t op = BPF_OP(insn->code);    // which alu operation
        uint8_t src = BPF_SRC(insn->code);  // bpf_k or bpf_x

        // Pick mnemonic based on Optional
        const char *mn = NULL;
        switch(op) {
            case BPF_ADD: mn = "add"; break;
            case BPF_SUB: mn = "sub"; break;
            case BPF_MUL: mn = "mul"; break;
            case BPF_DIV: mn = "div"; break;
            case BPF_AND: mn = "and"; break;
            case BPF_OR:  mn = "or"; break;
            case BPF_LSH: mn = "lsh"; break;
            case BPF_RSH: mn = "rsh"; break;
            default:
                printf("??? (alu op=0x%02x\n", op);
                return;
        }

        // Print operand based on source
        if (src == BPF_K) {
            // immediate constant comes from k
            printf("%s #0x%x\n", mn, insn->k);
        } else {
            // operand is the X register
            printf("%s x\n", mn);
        }


    } else if (class == BPF_RET) {
        uint8_t rval = BPF_RVAL(insn->code);

        if (rval == BPF_K) {
            // ret #k
            printf("ret #0x%x\n", insn->k);
        } else if (rval == BPF_A) {
            // ret a
            printf("ret a\n");
        } else {
            printf("ret ??? (rval=0x%02x)\n", rval);
        }
    }
    else {
        printf("??? (class=0x%02x)\n", class);
    }
}

int main() {
    struct sock_filter test = { 0x06, 0, 0, 0xffffffff };
    disasm_one(&test, 0);
    return 0;
};
