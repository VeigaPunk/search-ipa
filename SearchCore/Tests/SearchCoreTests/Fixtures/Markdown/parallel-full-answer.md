# Grid-scale batteries are becoming the default answer to peak demand

Utilities used to treat battery storage as a pilot project.[1] In 2026 storage is the fastest technology to deploy when a grid needs more capacity at the evening peak, and the order books at the largest suppliers are sold out into 2028. The economics changed first, and the engineering followed.[2][3]

## Why the economics flipped

The cost of a four-hour lithium-iron-phosphate system fell below $180 per kilowatt-hour at the pack level this year, while gas peakers stayed exposed to volatile fuel prices. At the same time, grid operators began paying storage for fast frequency response, a service that batteries provide faster than any thermal plant.

Three forces are doing most of the work:

- Cell manufacturing scaled up faster than demand, pushing prices down across every chemistry.
- Interconnection queues now treat storage as a modular resource, which shortens the review path.
- Utilities are signing 15-year capacity contracts instead of one-off procurements.

The Energy Information Administration publishes the monthly build numbers, and the trend line is hard to argue with.

## What still limits deployment

Transmission is the bottleneck. A battery can be built in eighteen months, but the line that connects it to the bulk grid can take a decade. Developers have responded by siting projects next to retiring coal plants, where the interconnection already exists.

| Metric | 2020 | 2026 |
| --- | --- | --- |
| Installed four-hour cost | $420/kWh | $175/kWh |
| Typical build time | 24 months | 14 months |
| Contract length | 5 years | 15 years |

A rough model of the arbitrage revenue for a two-hour system looks like this:

```python
def daily_revenue(power_mw, spread, cycles=1.0):
    energy_mwh = power_mw * 2
    return energy_mwh * spread * cycles

print(daily_revenue(power_mw=100, spread=85, cycles=1.3))
```

The remaining question is not whether storage wins at the peak, but how quickly the grid can connect it.[4, 7] Analysts now expect four-hour systems to supply roughly 12% of evening demand in the largest markets by 2030.
