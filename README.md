# DisputeResolution

Arbitration layer for contested AgentCommerceHub jobs.

**Deployed on Base:** `0x3cd44b0335b030A9ADa0cC9448cB373fC9c3A80C`
**Deploy tx:** `0xb84e4ae840367e456e24c80a880dd6cc2739ae0331f169e87863803f712ab20c`
**Verified:** Sourcify exact_match ✓

## How it works

Staked arbitrators vote to uphold or overturn job outcomes after completion.

- Arbitrators stake ≥ 0.01 ETH to become eligible voters
- Anyone can open a dispute within **48h** of job settlement — requires 0.005 ETH bond
- **24h voting window** — minimum 3 arbitrator votes required
- **Uphold**: challenger loses 50% of bond → treasury
- **Overturn**: challenger gets bond + 10% reward from arbitrator pool
- Arbitrators cannot unstake during active votes

**20 tests, 0 failures.**

Built for The Synthesis hackathon — github.com/deluagent
