// SPDX-License-Identifier: AEL
pragma solidity ^0.8.23;

import { Test, Vm } from "forge-std/Test.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { AccumulatorVault } from "../src/AccumulatorVault.sol";
import { ChainlinkAdapterFactory } from "../src/ChainlinkAdapterFactory.sol";
import { Coin, CoinConfig } from "../src/Coin.sol";
import { Karma } from "../src/Karma.sol";
import { KarmaAdapterFactory } from "../src/KarmaAdapterFactory.sol";
import { PredictionPool } from "../src/PredictionPool.sol";
import { PredictionPoolFactory } from "../src/PredictionPoolFactory.sol";
import { ChainlinkOracle } from "../src/oracles/ChainlinkOracle.sol";
import { IAggregatorV3 } from "../src/interfaces/IAggregatorV3.sol";
import { IOracle } from "../src/interfaces/IOracle.sol";
import { MockBaseToken, MockFeeOnTransferToken } from "./mocks/Mocks.sol";

contract MockFeed is IAggregatorV3 {
    uint8 public immutable override decimals;
    string public override description = "Test feed";
    int256 public answer;

    constructor(uint8 decimals_, int256 answer_) {
        decimals = decimals_;
        answer = answer_;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return (1, answer, block.timestamp, block.timestamp, 1);
    }
}

    contract MockOracle is IOracle {
        uint256 public value;

        constructor(uint256 initialValue) {
            value = initialValue;
        }

        function setValue(uint256 newValue) external {
            value = newValue;
        }

        function readValue() external view returns (uint256) {
            return value;
        }

        function readValueInterval() external view returns (uint256, uint256) {
            return (value, value);
        }

        function lastUpdated() external view returns (uint256) {
            return block.timestamp;
        }

        function description() external pure returns (string memory) {
            return "Test oracle";
        }
    }

    contract PoolSystemTest is Test {
        uint256 private constant INITIAL_DEPOSIT = 1_000e18;
        uint256 private constant MINT_FEE = 500;
        uint256 private constant BURN_FEE = 500;
        uint256 private constant CREATOR_FEE = 500;
        uint256 private constant DEV_FEE = 300;

        address private dev = makeAddr("dev");
        address private receiver = makeAddr("receiver");
        address private nextDev = makeAddr("nextDev");
        address private nextReceiver = makeAddr("nextReceiver");
        address private trader = makeAddr("trader");

        MockBaseToken private baseToken;
        MockOracle private initialOracle;
        AccumulatorVault private vault;
        PredictionPoolFactory private poolFactory;
        PredictionPool private pool;
        Coin private bull;
        Coin private bear;

        function setUp() public {
            baseToken = new MockBaseToken();
            initialOracle = new MockOracle(1e18);
            vault = new AccumulatorVault(dev, receiver);
            poolFactory = new PredictionPoolFactory(address(vault));

            baseToken.mint(address(this), INITIAL_DEPOSIT);
            baseToken.approve(address(poolFactory), type(uint256).max);
            pool = PredictionPool(
                poolFactory.createPool(
                    "Karma market",
                    address(baseToken),
                    address(initialOracle),
                    "Bull",
                    "BULL",
                    "Bear",
                    "BEAR",
                    MINT_FEE,
                    BURN_FEE,
                    CREATOR_FEE,
                    DEV_FEE,
                    INITIAL_DEPOSIT
                )
            );
            bull = pool.bullCoin();
            bear = pool.bearCoin();
        }

        function test_poolCreationSetsFeesAndInitialLiquidity() public view {
            assertEq(pool.owner(), address(this));
            assertEq(address(pool.accumulatorVault()), address(vault));
            assertEq(pool.devFee(), DEV_FEE);
            assertEq(bull.devFee(), DEV_FEE);
            assertEq(bear.devFee(), DEV_FEE);
            assertEq(baseToken.balanceOf(address(bull)), INITIAL_DEPOSIT / 2);
            assertEq(baseToken.balanceOf(address(bear)), INITIAL_DEPOSIT / 2);
            assertEq(bull.balanceOf(address(this)), INITIAL_DEPOSIT / 2);
            assertEq(bear.balanceOf(address(this)), INITIAL_DEPOSIT / 2);
            assertEq(poolFactory.getPoolCount(), 1);
        }

        function test_chainlinkAdapterScalesAndCachesFeed() public {
            MockFeed feed = new MockFeed(8, 2_500e8);
            ChainlinkAdapterFactory factory = new ChainlinkAdapterFactory();

            address adapter = factory.createAdapter(address(feed));
            ChainlinkOracle oracle = ChainlinkOracle(adapter);

            assertEq(oracle.readValue(), 2_500e18);
            assertEq(factory.getAdapter(address(feed)), adapter);
            assertEq(factory.createAdapter(address(feed)), adapter);
        }

        function test_devCanUpdateReceiverAndTransferRoleInTwoSteps() public {
            vm.prank(dev);
            vault.setDevFeeReceiver(nextReceiver);
            assertEq(vault.devFeeReceiver(), nextReceiver);

            vm.prank(dev);
            vault.proposeDevTransfer(nextDev);
            assertEq(vault.pendingDev(), nextDev);

            vm.expectRevert(AccumulatorVault.NotPendingDev.selector);
            vault.acceptDevTransfer();

            vm.prank(nextDev);
            vault.acceptDevTransfer();
            assertEq(vault.dev(), nextDev);
            assertEq(vault.pendingDev(), address(0));
        }

        function test_devFeesAccumulateAndFlushToReceiver() public {
            uint256 amountIn = 100e18;
            baseToken.mint(trader, amountIn);
            vm.startPrank(trader);
            baseToken.approve(address(bull), amountIn);
            bull.buy(trader, amountIn);
            vm.stopPrank();

            uint256 expectedDevFee = (amountIn * DEV_FEE) / 100_000;
            assertEq(baseToken.balanceOf(address(vault)), expectedDevFee);
            assertEq(baseToken.balanceOf(receiver), 0);

            vm.prank(dev);
            vault.flushToken(address(baseToken));
            assertEq(baseToken.balanceOf(address(vault)), 0);
            assertEq(baseToken.balanceOf(receiver), expectedDevFee);
        }

        function test_sellChargesAndAccumulatesDevFee() public {
            uint256 amountIn = 100e18;
            baseToken.mint(trader, amountIn);
            vm.startPrank(trader);
            baseToken.approve(address(bull), amountIn);
            uint256 coinOut = bull.buy(trader, amountIn);
            uint256 amountOut = bull.sell(coinOut / 2);
            vm.stopPrank();

            assertGt(amountOut, 0);
            assertGt(baseToken.balanceOf(address(vault)), (amountIn * DEV_FEE) / 100_000);
        }

        function test_karmaCanBeCreatedForPoolAndSetAsOracle() public {
            KarmaAdapterFactory karmaFactory = new KarmaAdapterFactory();
            address karmaAddress = karmaFactory.createKarma(address(pool), 0, 0, "Karma");
            Karma karma = Karma(karmaAddress);

            bull.approve(karmaAddress, type(uint256).max);
            bear.approve(karmaAddress, type(uint256).max);
            karma.lock(bull.balanceOf(address(this)), bear.balanceOf(address(this)));
            karma.submitPrice(150e18);
            pool.updateOracle(karmaAddress);

            assertEq(address(pool.oracle()), karmaAddress);
            assertEq(pool.getCurrentPrice(), 150e18);
        }

        function test_onlyPoolCanChangeCoinPairOrMoveReserves() public {
            vm.expectRevert(Coin.OnlyPredictionPool.selector);
            bull.setOtherCoin(address(0x1234));

            vm.expectRevert(Coin.OnlyPredictionPool.selector);
            bull.transferReserveToOther(1);
        }

        function test_buyEmitsAccurateReservesAndSupply() public {
            initialOracle.setValue(1.1e18);

            uint256 amountIn = 100e18;
            baseToken.mint(trader, amountIn);

            vm.startPrank(trader);
            baseToken.approve(address(bull), amountIn);

            vm.recordLogs();
            uint256 coinOut = bull.buy(trader, amountIn);
            vm.stopPrank();

            uint256 bullReserveAfter = baseToken.balanceOf(address(bull));
            uint256 bullSupplyAfter = bull.totalSupply();

            Vm.Log[] memory entries = vm.getRecordedLogs();
            bytes32 mintSig =
                keccak256("Mint(address,address,uint256,uint256,uint256,uint256,uint256,uint256)");
            bool foundMint = false;

            for (uint256 i = 0; i < entries.length; i++) {
                if (entries[i].emitter == address(bull) && entries[i].topics[0] == mintSig) {
                    foundMint = true;
                    address from = address(uint160(uint256(entries[i].topics[1])));
                    address to = address(uint160(uint256(entries[i].topics[2])));
                    (
                        uint256 emittedAmountAsset,
                        uint256 emittedAmountCoin,
                        uint256 emittedPrice,
                        uint256 emittedSupplyAfter,
                        uint256 emittedReserveAfter,
                        uint256 emittedFeePaid
                    ) = abi.decode(
                        entries[i].data, (uint256, uint256, uint256, uint256, uint256, uint256)
                    );

                    assertEq(from, trader);
                    assertEq(to, trader);
                    assertEq(emittedAmountAsset, amountIn);
                    assertEq(emittedAmountCoin, coinOut);
                    assertEq(coinOut, 90_134_516_862_551_710_913);
                    // Post-rebalance bull reserve = 547_511_312_217_194_570_136; ceil(reserve * 100_000 / 500e18) = 109_503.
                    assertEq(emittedPrice, 109_503);
                    assertEq(emittedSupplyAfter, bullSupplyAfter);
                    assertEq(emittedReserveAfter, bullReserveAfter);
                    // Fees = 0.5% mint + 0.3% dev + 0.5% creator = 1.3% of 100e18.
                    assertEq(emittedFeePaid, 1.3e18);
                    break;
                }
            }
            assertTrue(foundMint, "Mint event not emitted");
        }

        function test_sellEmitsAccurateReservesAndSupply() public {
            uint256 amountIn = 100e18;
            baseToken.mint(trader, amountIn);

            vm.startPrank(trader);
            baseToken.approve(address(bull), amountIn);
            uint256 coinOut = bull.buy(trader, amountIn);

            initialOracle.setValue(0.9e18);

            uint256 burnAmount = coinOut / 2;
            vm.recordLogs();
            uint256 assetOut = bull.sell(burnAmount);
            vm.stopPrank();

            uint256 bullReserveAfterSell = baseToken.balanceOf(address(bull));
            uint256 bullSupplyAfterSell = bull.totalSupply();

            Vm.Log[] memory entries = vm.getRecordedLogs();
            bytes32 burnSig =
                keccak256("Burn(address,uint256,uint256,uint256,uint256,uint256,uint256)");
            bool foundBurn = false;

            for (uint256 i = 0; i < entries.length; i++) {
                if (entries[i].emitter == address(bull) && entries[i].topics[0] == burnSig) {
                    foundBurn = true;
                    address from = address(uint160(uint256(entries[i].topics[1])));
                    (
                        uint256 emittedAmountAsset,
                        uint256 emittedAmountCoin,
                        uint256 emittedPrice,
                        uint256 emittedSupplyAfter,
                        uint256 emittedReserveAfter,
                        uint256 emittedFeePaid
                    ) = abi.decode(
                        entries[i].data, (uint256, uint256, uint256, uint256, uint256, uint256)
                    );

                    assertEq(from, trader);
                    assertEq(emittedAmountAsset, assetOut);
                    assertEq(assetOut, 44_008_084_575_000_000_000);
                    assertEq(emittedAmountCoin, burnAmount);
                    // Post-rebalance bull reserve = 540_925_836_092_656_429_011, supply = 598.7e18; floor(...) = 90_350.
                    assertEq(emittedPrice, 90_350);
                    assertEq(emittedSupplyAfter, bullSupplyAfterSell);
                    assertEq(emittedReserveAfter, bullReserveAfterSell);
                    // Fees = 0.5% burn + 0.3% dev + 0.5% creator = 1.3% of (49.35e18 * 90_350 / 100_000).
                    assertEq(emittedFeePaid, 579_640_425_000_000_000);
                    break;
                }
            }
            assertTrue(foundBurn, "Burn event not emitted");
        }

        error OracleReadFailed();

        function test_sellChecksSupplyBeforeRebalance() public {
            uint256 supply = bull.totalSupply();
            vm.mockCallRevert(
                address(initialOracle),
                abi.encodeCall(IOracle.readValue, ()),
                abi.encodeWithSelector(OracleReadFailed.selector)
            );

            vm.expectRevert(Coin.SupplyWouldBecomeZero.selector);
            bull.sell(supply);

            vm.expectRevert(OracleReadFailed.selector);
            bull.sell(1);
        }

        function test_constructorRejectsSelfAsFeeReceiver() public {
            _assertSelfFeeReceiverReverts(true);
            _assertSelfFeeReceiverReverts(false);
        }

        function _assertSelfFeeReceiverReverts(bool selfVaultCreator) private {
            uint64 nonce = vm.getNonce(address(this));
            address predicted = vm.computeCreateAddress(address(this), nonce);
            CoinConfig memory config = CoinConfig({
                name: "Bull",
                symbol: "BULL",
                asset: address(baseToken),
                vaultCreator: selfVaultCreator ? predicted : address(this),
                predictionPool: address(pool),
                accumulatorVault: selfVaultCreator ? address(vault) : predicted,
                mintFee: MINT_FEE,
                burnFee: BURN_FEE,
                creatorFee: CREATOR_FEE,
                devFee: DEV_FEE
            });
            vm.expectRevert(Coin.ZeroAddress.selector);
            new Coin(config);
        }

        event Rebalanced(
            address indexed caller,
            uint256 indexed blockNumber,
            uint256 oldPrice,
            uint256 newPrice,
            uint256 priceChangePercent,
            uint256 bullReservesBefore,
            uint256 bearReservesBefore,
            uint256 bullReservesAfter,
            uint256 bearReservesAfter,
            uint256 transferAmount,
            bool wasTransferToBull,
            uint256 timestamp
        );

        function test_rebalanceEmitsAccurateReserves() public {
            initialOracle.setValue(2e18);
            uint256 bullBefore = baseToken.balanceOf(address(bull));
            uint256 bearBefore = baseToken.balanceOf(address(bear));

            uint256 expectedTransfer = 300e18;
            uint256 expectedBullAfter = bullBefore + expectedTransfer;
            uint256 expectedBearAfter = bearBefore - expectedTransfer;

            vm.expectEmit(true, true, false, true, address(pool));
            emit Rebalanced(
                address(this),
                block.number,
                1e18,
                2e18,
                10_000,
                bullBefore,
                bearBefore,
                expectedBullAfter,
                expectedBearAfter,
                expectedTransfer,
                true,
                block.timestamp
            );

            pool.rebalance();

            uint256 bullAfter = baseToken.balanceOf(address(bull));
            uint256 bearAfter = baseToken.balanceOf(address(bear));
            assertEq(bullAfter, expectedBullAfter);
            assertEq(bearAfter, expectedBearAfter);
            assertEq(bullAfter, 800e18);
            assertEq(bearAfter, 200e18);
        }

        function test_rebalanceEmitsAccurateReserves_transferToBear() public {
            initialOracle.setValue(5e17);
            uint256 bullBefore = baseToken.balanceOf(address(bull));
            uint256 bearBefore = baseToken.balanceOf(address(bear));

            uint256 expectedTransfer = 300e18;
            uint256 expectedBullAfter = bullBefore - expectedTransfer;
            uint256 expectedBearAfter = bearBefore + expectedTransfer;

            vm.expectEmit(true, true, false, true, address(pool));
            emit Rebalanced(
                address(this),
                block.number,
                1e18,
                5e17,
                5_000,
                bullBefore,
                bearBefore,
                expectedBullAfter,
                expectedBearAfter,
                expectedTransfer,
                false,
                block.timestamp
            );

            pool.rebalance();

            uint256 bullAfter = baseToken.balanceOf(address(bull));
            uint256 bearAfter = baseToken.balanceOf(address(bear));
            assertEq(bullAfter, expectedBullAfter);
            assertEq(bearAfter, expectedBearAfter);
            assertEq(bullAfter, 200e18);
            assertEq(bearAfter, 800e18);
        }

        function test_rebalance_zeroTransferWhenPriceUnchanged() public {
            uint256 bullBefore = baseToken.balanceOf(address(bull));
            uint256 bearBefore = baseToken.balanceOf(address(bear));

            pool.rebalance();

            assertEq(baseToken.balanceOf(address(bull)), bullBefore);
            assertEq(baseToken.balanceOf(address(bear)), bearBefore);
            assertEq(pool.previousPrice(), 1e18);
        }

        function test_rebalanceKeepsBearReserveAfterHugeRise() public {
            initialOracle.setValue(1e30);
            pool.rebalance();
            initialOracle.setValue(2e30);
            pool.rebalance();
            assertEq(baseToken.balanceOf(address(bear)), 1);

            initialOracle.setValue(1e18);
            pool.rebalance();
            assertGt(baseToken.balanceOf(address(bear)), 1);
        }

        function test_rebalanceKeepsBullReserveAfterHugeFall() public {
            initialOracle.setValue(1e6);
            pool.rebalance();
            initialOracle.setValue(5e5);
            pool.rebalance();
            assertEq(baseToken.balanceOf(address(bull)), 1);

            initialOracle.setValue(1e18);
            pool.rebalance();
            assertGt(baseToken.balanceOf(address(bull)), 1);
        }

        function _createPoolWithToken(address token) private {
            poolFactory.createPool(
                "FOT pool",
                token,
                address(initialOracle),
                "Bull",
                "BULL",
                "Bear",
                "BEAR",
                MINT_FEE,
                BURN_FEE,
                CREATOR_FEE,
                DEV_FEE,
                INITIAL_DEPOSIT
            );
        }

        function test_createPool_revertsOnFeeOnTransferToken() public {
            MockFeeOnTransferToken fotToken = new MockFeeOnTransferToken();
            fotToken.mint(address(this), INITIAL_DEPOSIT);
            fotToken.approve(address(poolFactory), type(uint256).max);

            vm.expectRevert(PredictionPoolFactory.FeeOnTransferNotSupported.selector);
            _createPoolWithToken(address(fotToken));
        }

        function test_createPool_revertsOnFeeOnTransferToken_poolDepositCheck() public {
            MockFeeOnTransferToken fotToken = new MockFeeOnTransferToken();
            fotToken.mint(address(this), INITIAL_DEPOSIT);
            fotToken.approve(address(poolFactory), type(uint256).max);

            // Exempt factory transferFrom so factory check passes;
            // Pool's safeTransferFrom in initialize is taxed and triggers line 172 check.
            fotToken.setExemptRecipient(address(poolFactory));

            vm.expectRevert(PredictionPool.FeeOnTransferNotSupported.selector);
            _createPoolWithToken(address(fotToken));
        }

        function test_createPool_revertsOnFeeOnTransferToken_bullDepositCheck() public {
            MockFeeOnTransferToken fotToken = new MockFeeOnTransferToken();
            fotToken.mint(address(this), INITIAL_DEPOSIT);
            fotToken.approve(address(poolFactory), type(uint256).max);

            // Disable transferFrom fee so factory pull and pool pull both succeed;
            // Tax 1st transfer (pool -> bullCoin deposit) to trigger line 177 check.
            fotToken.setFeeOnTransferFrom(false);
            fotToken.setTaxOnlyTransferIndex(1);

            vm.expectRevert(PredictionPool.FeeOnTransferNotSupported.selector);
            _createPoolWithToken(address(fotToken));
        }

        function test_createPool_revertsOnFeeOnTransferToken_bearDepositCheck() public {
            MockFeeOnTransferToken fotToken = new MockFeeOnTransferToken();
            fotToken.mint(address(this), INITIAL_DEPOSIT);
            fotToken.approve(address(poolFactory), type(uint256).max);

            // Disable transferFrom fee so factory pull and pool pull both succeed;
            // Tax 2nd transfer (pool -> bearCoin deposit) to trigger line 182 check.
            fotToken.setFeeOnTransferFrom(false);
            fotToken.setTaxOnlyTransferIndex(2);

            vm.expectRevert(PredictionPool.FeeOnTransferNotSupported.selector);
            _createPoolWithToken(address(fotToken));
        }

        function _setupSenderDebitToken(uint256 taxIndex)
            private
            returns (MockFeeOnTransferToken fotToken)
        {
            fotToken = new MockFeeOnTransferToken();
            fotToken.mint(address(this), INITIAL_DEPOSIT);
            fotToken.approve(address(poolFactory), type(uint256).max);
            fotToken.setFeeOnTransferFrom(false);
            fotToken.setSenderDebitOnly(true);
            fotToken.setTaxOnlyTransferIndex(taxIndex);
        }

        function test_createPool_revertsOnSenderDebitToken_bullDepositCheck() public {
            MockFeeOnTransferToken fotToken = _setupSenderDebitToken(1);

            vm.expectRevert(PredictionPool.FeeOnTransferNotSupported.selector);
            _createPoolWithToken(address(fotToken));
        }

        function test_createPool_revertsOnSenderDebitToken_bearDepositCheck() public {
            MockFeeOnTransferToken fotToken = _setupSenderDebitToken(2);

            uint64 nonce = vm.getNonce(address(poolFactory));
            address predictedPool = vm.computeCreateAddress(address(poolFactory), nonce);
            fotToken.mint(predictedPool, 10e18);

            vm.expectRevert(PredictionPool.FeeOnTransferNotSupported.selector);
            _createPoolWithToken(address(fotToken));
        }

        error ReserveTransferFailed();

        function test_rebalanceRevertsAndRollsBackPreviousPrice_toBull() public {
            uint256 oldPrice = pool.previousPrice();
            initialOracle.setValue(1.1e18);

            vm.mockCallRevert(
                address(bear),
                abi.encodeWithSelector(Coin.transferReserveToOther.selector),
                abi.encodeWithSelector(ReserveTransferFailed.selector)
            );

            vm.expectRevert(ReserveTransferFailed.selector);
            pool.rebalance();

            assertEq(pool.previousPrice(), oldPrice);
        }

        function test_rebalanceRevertsAndRollsBackPreviousPrice_toBear() public {
            uint256 oldPrice = pool.previousPrice();
            initialOracle.setValue(0.9e18);

            vm.mockCallRevert(
                address(bull),
                abi.encodeWithSelector(Coin.transferReserveToOther.selector),
                abi.encodeWithSelector(ReserveTransferFailed.selector)
            );

            vm.expectRevert(ReserveTransferFailed.selector);
            pool.rebalance();

            assertEq(pool.previousPrice(), oldPrice);
        }
    }
