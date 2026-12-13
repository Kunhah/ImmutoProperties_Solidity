# ImmutoProperties: tokenized real estate contracts

Solidity contracts for trading tokenized assets and crowdfunding property projects, with identity checks in the style of ERC-3643.

> **Prototype. Not audited. Do not use with real funds.**

## Contracts

| Contract | Purpose |
|----------|---------|
| `IdentityRegistry` | Records which addresses are verified (KYC) and accredited |
| `ERC3643CompliantTokenizedMarketplace` | ERC-1155 assets with minter roles, identity-gated transfers, an optional compliance module, and an order book |
| `TokenizedCrowdfund` | Project funding in a stablecoin, token distribution to funders, milestone voting and withdrawals |
| `ERC20Trade`, `ERC721Trade`, `ERC1155Trade` | Tokens with a built-in buy/sell order book |
| `ExternalERC20Trade`, `ExternalERC721Trade`, `ExternalERC1155Trade` | Order books for tokens deployed elsewhere |
| `ExternalERC3643Trade` | Order book for external collections that expose identity and compliance hooks |

`Referral` is a minimal placeholder.

## Crowdfunding flow

1. A verified planner creates a project. Its milestones must add up to the goal minus the platform fee.
2. Verified funders contribute up to the goal. If the goal is missed, they take refunds.
3. `activateProject` takes the fee, and each funder mints their own tokens with `claimTokens`.
4. Funders vote on milestones, weighted by contribution and capped per wallet. Approved milestones release funds.

## Design choices

- Each project has its own escrow balance, so one project cannot spend another's funds.
- Voting weight comes from contributions, not token balances, so tokens cannot be moved to vote twice.
- Token claims are pulled one investor at a time, so no loop or single account can block the others.
- A flat discount on an order applies once, not on every partial fill.

## Known limitations

- Funds stay in escrow if funders never approve a milestone.
- The stablecoin must be a standard ERC-20, without transfer fees or rebasing.
- Funders need to check a project's token contract before contributing.

## Stack

Solidity 0.8.28, Foundry, OpenZeppelin.

## Build and test

```sh
git submodule update --init --recursive
forge build
forge test
```

Tests cover identity checks on minting and transfers, the crowdfunding escrow, voting, claims and refunds, and part of the order books. The ERC-721 and external order books are not covered yet.

## Deploy

`script/Deploy.s.sol` deploys the identity registry and the compliant marketplace. It reads `DEPLOYER_PRIVATE_KEY` and, optionally, `TOKEN_BASE_URI` from the environment.

```sh
forge script script/Deploy.s.sol --rpc-url <RPC_URL> --broadcast
```

## License

MIT
