/*
 * A module for the patch-engine test to patch.
 *
 * The engine's build table names addresses inside the Intel blob, which
 * cannot be loaded on the host (it wants bionic), so the test patches THIS
 * module instead: it is a real shared object, loaded the real way, with
 * real program headers and real page protections.
 *
 * The bytes are exported so the test can find them with dlsym() and turn
 * the address into the vaddr the engine expects.
 *
 * The probe and its neighbours are const, so they land in .rodata and their
 * page is mapped r-x.  That is deliberate: the engine has to make the page
 * writable before it can write the byte, and put the write permission back
 * afterwards.  A writable probe would skip that whole path and the test
 * would prove nothing about the mprotect().
 *
 * The last byte is NOT const: it lands in .data, which is mapped rw-.  It is
 * the guard against the bug the reference implementation has -- mprotect()ing
 * a hard-coded range that covers .text and .data, then putting it back to
 * r-x, strips the write permission from .data and the translator faults on
 * its first global write.  The engine only ever touches the ONE page that
 * holds the byte it is patching, so this byte's page must still be writable
 * after the patch.
 */
const unsigned char nb_test_probe = 0x01;      /* the byte the test patches */
const unsigned char nb_test_neighbour = 0x02;  /* must not be touched */
const unsigned char nb_test_other = 0x03;      /* must not be touched */
unsigned char nb_test_data = 0x04;             /* must stay writable */
