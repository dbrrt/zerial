import { readFileSync } from "node:fs";
import { z } from "zod";

const Record = z.object({
  id: z.number().int().min(1),
  name: z.string().min(1).max(64),
  email: z.string().min(3).max(64),
  active: z.boolean(),
  score: z.number().min(0),
  tags: z.array(z.string()).max(8),
  address: z.object({ street: z.string(), city: z.string(), zip: z.number().int().min(1000).max(9999) }),
  bio: z.string(),
});
const Records = z.array(Record);

const bytes = readFileSync(process.argv[2]);
const samples = [];
const start = performance.now();
while (performance.now() - start < 3000) {
  const t = process.hrtime.bigint();
  const records = Records.parse(JSON.parse(bytes.toString("utf8")));
  if (records.length !== 5000) throw new Error("wrong count");
  samples.push(Number(process.hrtime.bigint() - t));
}
samples.sort((a, b) => a - b);
console.log(samples[samples.length >> 1]);
