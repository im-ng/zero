base-linux-amd-musl:
	zig build -Dtarget=x86_64-linux-musl -Dkafka=false -Dduckdb=false -Dcpu=baseline --release=safe --summary all
	
fmt:
	zig fmt --check .
