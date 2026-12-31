// PORTO base circuits - general-purpose ZK transition.
// Domain-specific circuits live under examples/*/circuits/.
program porto_circuits.aleo {

    fn main(private a: u32) -> u32 {
        assert(a > 0u32);
        let c: u32 = a + 10u32;
        return c;
    }
}
