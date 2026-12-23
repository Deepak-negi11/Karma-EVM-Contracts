// SPDX-License-Identifier: AEL
pragma solidity ^0.8.23;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { PredictionPool, PredictionPoolConfig } from "./PredictionPool.sol";
import { CoinFactory } from "./CoinFactory.sol";
import { IOracle } from "./interfaces/IOracle.sol";

contract PredictionPoolFactory {
    using SafeERC20 for IERC20;

    uint256 public constant DENOMINATOR = 100_000;
    address public immutable accumulatorVault;
    CoinFactory public immutable coinFactory;

    address[] public allPools;
    mapping(address => address[]) public poolsByCreator;

    error InvalidAddress();
    error InvalidOracle();
    error InvalidFeeConfiguration();
    error FeeOnTransferNotSupported();

    event PoolCreated(
        address indexed pool,
        address indexed bullCoin,
        address indexed bearCoin,
        address creator,
        address oracle
    );

    constructor(address accumulatorVault_) {
        if (accumulatorVault_ == address(0)) revert InvalidAddress();
        accumulatorVault = accumulatorVault_;
        coinFactory = new CoinFactory();
    }

    /// @notice Creates a new prediction pool.
    /// @dev baseToken must be a standard ERC-20 token with exact-transfer semantics. Fee-on-transfer and rebasing tokens are not supported.
    function createPool(
        string memory name,
        address baseToken,
        address oracle,
        string memory bullName,
        string memory bullSymbol,
        string memory bearName,
        string memory bearSymbol,
        uint256 mintFee,
        uint256 burnFee,
        uint256 creatorFee,
        uint256 devFee,
        uint256 initialDeposit
    ) external returns (address pool) {
        return _createPool(
            PredictionPoolConfig({
                poolName: name,
                baseToken: baseToken,
                vaultCreator: msg.sender,
                oracle: oracle,
                accumulatorVault: accumulatorVault,
                coinFactory: address(coinFactory),
                bullName: bullName,
                bullSymbol: bullSymbol,
                bearName: bearName,
                bearSymbol: bearSymbol,
                mintFee: mintFee,
                burnFee: burnFee,
                creatorFee: creatorFee,
                devFee: devFee,
                initialDeposit: initialDeposit
            })
        );
    }

    function getAllPools() external view returns (address[] memory) {
        return allPools;
    }

    function getPoolCount() external view returns (uint256) {
        return allPools.length;
    }

    function _createPool(PredictionPoolConfig memory config) internal returns (address pool) {
        if (config.baseToken == address(0)) revert InvalidAddress();
        _checkOracle(config.oracle);
        if (
            config.mintFee + config.creatorFee + config.devFee > DENOMINATOR
                || config.burnFee + config.creatorFee + config.devFee > DENOMINATOR
        ) revert InvalidFeeConfiguration();

        PredictionPool newPool = new PredictionPool(config.vaultCreator, abi.encode(config));

        IERC20 token = IERC20(config.baseToken);
        if (config.initialDeposit > 0) {
            uint256 balanceBefore = token.balanceOf(address(this));
            token.safeTransferFrom(msg.sender, address(this), config.initialDeposit);
            if (token.balanceOf(address(this)) - balanceBefore != config.initialDeposit) {
                revert FeeOnTransferNotSupported();
            }
        }
        token.forceApprove(address(newPool), config.initialDeposit);
        newPool.initialize(config.initialDeposit);
        token.forceApprove(address(newPool), 0);

        pool = address(newPool);
        allPools.push(pool);
        poolsByCreator[msg.sender].push(pool);
        emit PoolCreated(
            pool,
            address(newPool.bullCoin()),
            address(newPool.bearCoin()),
            msg.sender,
            config.oracle
        );
    }

    function _checkOracle(address oracle) internal view {
        if (oracle == address(0) || oracle.code.length == 0) revert InvalidOracle();
        // slither-disable-next-line unused-return
        try IOracle(oracle).readValue() returns (uint256) { }
        catch {
            revert InvalidOracle();
        }
    }
}
