use serde::Deserialize;
use std::time::{Duration, Instant};
use validator::Validate;

#[derive(Deserialize, Validate)]
#[allow(dead_code)]
struct Address {
    street: String,
    city: String,
    #[validate(range(min = 1000, max = 9999))]
    zip: u32,
}

#[derive(Deserialize, Validate)]
#[allow(dead_code)]
struct Record {
    #[validate(range(min = 1))]
    id: u64,
    #[validate(length(min = 1, max = 64))]
    name: String,
    #[validate(length(min = 3, max = 64))]
    email: String,
    active: bool,
    #[validate(range(min = 0.0))]
    score: f64,
    #[validate(length(max = 8))]
    tags: Vec<String>,
    #[validate(nested)]
    address: Address,
    bio: String,
}

fn main() {
    let text = std::fs::read(std::env::args().nth(1).unwrap()).unwrap();
    let mut samples = vec![];
    let start = Instant::now();
    while start.elapsed() < Duration::from_secs(3) {
        let t = Instant::now();
        let records: Vec<Record> = serde_json::from_slice(&text).unwrap();
        for r in &records {
            r.validate().unwrap();
        }
        assert_eq!(records.len(), 5000);
        drop(records);
        samples.push(t.elapsed().as_nanos());
    }
    samples.sort();
    println!("{}", samples[samples.len() / 2]);
}
