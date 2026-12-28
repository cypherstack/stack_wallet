bool shouldSkipMwcFeeEstimate({required int amount, required int available}) =>
    amount <= 0 || available <= 0;

int estimateMwcRestoreHeight(DateTime date) {
  final int secondsSinceEpoch = date.millisecondsSinceEpoch ~/ 1000;
  // MWC mainnet genesis, 2019-11-11 09:00 UTC, at height zero.
  // https://github.com/mwcproject/mwc-node/blob/4e7126890f1d3e8159ab367db64fa3752bb2735c/core/src/genesis.rs#L161-L167
  const int genesisTime = 1573462800;
  const int overestimateSecondsPerBlock = 61;
  final int chosenSeconds = secondsSinceEpoch - genesisTime;
  final int approximateHeight = chosenSeconds ~/ overestimateSecondsPerBlock;
  return approximateHeight < 0 ? 0 : approximateHeight;
}
