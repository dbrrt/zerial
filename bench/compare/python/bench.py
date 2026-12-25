"""bench.py <pydantic|msgspec> <file>: prints the median nanoseconds per document."""

import sys
import time
from typing import Annotated


def pydantic_reader():
    from pydantic import BaseModel, Field, TypeAdapter

    class Address(BaseModel):
        street: str
        city: str
        zip: Annotated[int, Field(ge=1000, le=9999)]

    class Record(BaseModel):
        id: Annotated[int, Field(ge=1)]
        name: Annotated[str, Field(min_length=1, max_length=64)]
        email: Annotated[str, Field(min_length=3, max_length=64)]
        active: bool
        score: Annotated[float, Field(ge=0)]
        tags: Annotated[list[str], Field(max_length=8)]
        address: Address
        bio: str

    return TypeAdapter(list[Record]).validate_json


def msgspec_reader():
    from msgspec import Meta, Struct, json

    class Address(Struct):
        street: str
        city: str
        zip: Annotated[int, Meta(ge=1000, le=9999)]

    class Record(Struct):
        id: Annotated[int, Meta(ge=1)]
        name: Annotated[str, Meta(min_length=1, max_length=64)]
        email: Annotated[str, Meta(min_length=3, max_length=64)]
        active: bool
        score: Annotated[float, Meta(ge=0)]
        tags: Annotated[list[str], Meta(max_length=8)]
        address: Address
        bio: str

    return json.Decoder(list[Record]).decode


read = {"pydantic": pydantic_reader, "msgspec": msgspec_reader}[sys.argv[1]]()
with open(sys.argv[2], "rb") as f:
    text = f.read()
samples = []
start = time.monotonic()
while time.monotonic() - start < 3:
    t = time.perf_counter_ns()
    records = read(text)
    assert len(records) == 5000
    del records
    samples.append(time.perf_counter_ns() - t)
samples.sort()
print(samples[len(samples) // 2])
