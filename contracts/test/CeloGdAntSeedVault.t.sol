// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {CeloGdAntSeedVault, IERC20Like, ISuperfluidHostLike} from "../src/CeloGdAntSeedVault.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

interface Vm {
    struct Log {
        bytes32[] topics;
        bytes data;
        address emitter;
    }

    function warp(uint256 newTimestamp) external;

    function recordLogs() external;

    function getRecordedLogs() external returns (Log[] memory logs);
}

contract MockGdToken is IERC20Like {
    mapping(address => uint256) public override balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function transfer(address to, uint256 amount) external override returns (bool) {
        require(balanceOf[msg.sender] >= amount, "BALANCE");
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external override returns (bool) {
        require(balanceOf[from] >= amount, "BALANCE");
        require(allowance[from][msg.sender] >= amount, "ALLOWANCE");
        allowance[from][msg.sender] -= amount;
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        return true;
    }

    function transferAndCall(address to, uint256 amount, bytes calldata data) external returns (bool) {
        require(balanceOf[msg.sender] >= amount, "BALANCE");
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        (bool ok, bytes memory result) = to.call(abi.encodeWithSignature("onTokenTransfer(address,uint256,bytes)", msg.sender, amount, data));
        require(ok && abi.decode(result, (bool)), "CALLBACK");
        return true;
    }

    function erc777Send(address operator, address from, address to, uint256 amount, bytes calldata userData) external returns (bool) {
        require(balanceOf[from] >= amount, "BALANCE");
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        (bool ok, ) = to.call(
            abi.encodeWithSignature("tokensReceived(address,address,address,uint256,bytes,bytes)", operator, from, to, amount, userData, bytes(""))
        );
        require(ok, "TOKENS_RECEIVED");
        return true;
    }

    function callTokenFallback(address target, address from, uint256 amount, bytes calldata data) external returns (bool) {
        require(balanceOf[from] >= amount, "BALANCE");
        balanceOf[from] -= amount;
        balanceOf[target] += amount;
        (bool ok, ) = target.call(abi.encodeWithSignature("tokenFallback(address,uint256,bytes)", from, amount, data));
        return ok;
    }

    /// @dev Calls vault's tokensReceived with a caller-supplied `to` to trigger WrongReceiver checks.
    function callTokensReceivedWithTo(address target, address from, address to, uint256 amount, bytes calldata userData) external returns (bool) {
        (bool ok, ) = target.call(
            abi.encodeWithSignature("tokensReceived(address,address,address,uint256,bytes,bytes)", address(this), from, to, amount, userData, bytes(""))
        );
        return ok;
    }
}

contract MockCFA {
    mapping(address => int96) public flowRates;
    mapping(address => uint256) public flowUpdatedAt;
    bool public revertGetFlow;

    function setRevertGetFlow(bool shouldRevert) external {
        revertGetFlow = shouldRevert;
    }

    function setFlow(address sender, int96 flowRate) external {
        setFlowAt(sender, flowRate, block.timestamp);
    }

    function setFlowAt(address sender, int96 flowRate, uint256 timestamp) public {
        flowRates[sender] = flowRate;
        flowUpdatedAt[sender] = timestamp;
    }

    function getFlow(address, address sender, address) external view returns (uint256, int96, uint256, uint256) {
        if (revertGetFlow) revert("cfa failure");
        return (flowUpdatedAt[sender], flowRates[sender], 0, 0);
    }
}

contract MockSuperfluidHost {
    MockCFA public cfa;
    address public registeredApp;
    uint256 public registeredConfigWord;

    constructor(MockCFA cfa_) {
        cfa = cfa_;
    }

    function registerApp(uint256 configWord) external {
        registeredApp = msg.sender;
        registeredConfigWord = configWord;
    }

    /// @dev Sends raw calldata to `target` with the Host as msg.sender; bubbles up any revert.
    function forward(address target, bytes calldata data) external returns (bytes memory) {
        (bool ok, bytes memory ret) = target.call(data);
        require(ok, "FORWARD_FAILED");
        return ret;
    }

    /// @dev For testing:
    /// - stream callbacks: ctx = abi.encode(buyer) → userData only
    /// - depositFromAction: ctx = abi.encode(msgSender, userData)
    function decodeCtx(bytes calldata ctx) external pure returns (ISuperfluidHostLike.Context memory context) {
        if (ctx.length > 32) {
            (context.msgSender, context.userData) = abi.decode(ctx, (address, bytes));
        } else {
            context.userData = ctx;
        }
    }

    function createFlow(CeloGdAntSeedVault vault, address superToken, address sender, int96 flowRate, bytes calldata ctx) external returns (bytes memory) {
        bytes memory cbdata = vault.beforeAgreementCreated(superToken, address(cfa), bytes32(0), abi.encode(sender, address(vault)), ctx);
        cfa.setFlowAt(sender, flowRate, block.timestamp);
        return vault.afterAgreementCreated(superToken, address(cfa), bytes32(0), abi.encode(sender, address(vault)), cbdata, ctx);
    }

    function updateFlow(CeloGdAntSeedVault vault, address superToken, address sender, int96 flowRate, bytes calldata ctx) external returns (bytes memory) {
        bytes memory cbdata = vault.beforeAgreementUpdated(superToken, address(cfa), bytes32(0), abi.encode(sender, address(vault)), ctx);
        cfa.setFlowAt(sender, flowRate, block.timestamp);
        return vault.afterAgreementUpdated(superToken, address(cfa), bytes32(0), abi.encode(sender, address(vault)), cbdata, ctx);
    }

    function terminateFlow(CeloGdAntSeedVault vault, address superToken, address sender, bytes calldata ctx) external returns (bytes memory) {
        bytes memory cbdata = vault.beforeAgreementTerminated(superToken, address(cfa), bytes32(0), abi.encode(sender, address(vault)), ctx);
        // Timestamp 0: the vault must not depend on the CFA reporting a timestamp for a deleted flow.
        cfa.setFlowAt(sender, 0, 0);
        return vault.afterAgreementTerminated(superToken, address(cfa), bytes32(0), abi.encode(sender, address(vault)), cbdata, ctx);
    }

    /// @dev Fires the termination callback with arbitrary agreement data, as the Host would for any flow.
    function callAfterTerminated(
        CeloGdAntSeedVault vault,
        address superToken,
        address agreementClass,
        bytes calldata agreementData
    ) external returns (bytes memory) {
        return vault.afterAgreementTerminated(superToken, agreementClass, bytes32(0), agreementData, "", "");
    }

    /// @dev Simulates Host CALL_APP_ACTION → depositFromAction with injected ctx.msgSender.
    function callDepositFromAction(CeloGdAntSeedVault vault, address sender, uint256 amount, bytes calldata data) external returns (bytes memory) {
        return vault.depositFromAction(amount, data, abi.encode(sender, bytes("")));
    }

    function createFlowWrongReceiver(
        CeloGdAntSeedVault vault,
        address superToken,
        address sender,
        address receiver,
        int96 flowRate
    ) external returns (bytes memory) {
        cfa.setFlow(sender, flowRate);
        bytes memory cbdata = vault.beforeAgreementCreated(superToken, address(cfa), bytes32(0), abi.encode(sender, receiver), "");
        return vault.afterAgreementCreated(superToken, address(cfa), bytes32(0), abi.encode(sender, receiver), cbdata, "");
    }
}

contract MockStaticOracle {
    uint256 public quoteResult;
    address public expectedPool;

    function setQuoteResult(uint256 value) external {
        quoteResult = value;
    }

    function setExpectedPool(address pool) external {
        expectedPool = pool;
    }

    function quoteSpecificPoolsWithTimePeriod(
        uint128 baseAmount,
        address,
        address,
        address[] calldata pools,
        uint32
    ) external view returns (uint256 quoteAmount) {
        require(pools.length == 1, "expected single pinned pool");
        if (expectedPool != address(0)) {
            require(pools[0] == expectedPool, "unexpected pool");
        }
        return (quoteResult * baseAmount) / 1e18;
    }
}

contract MockRevertingOracle {
    function quoteSpecificPoolsWithTimePeriod(uint128, address, address, address[] calldata, uint32) external pure returns (uint256) {
        revert("oracle failure");
    }
}

contract UserProxy {
    MockGdToken public token;
    CeloGdAntSeedVault public vault;
    address public buyer;

    constructor(MockGdToken token_, CeloGdAntSeedVault vault_, address buyer_) {
        token = token_;
        vault = vault_;
        buyer = buyer_;
    }

    function approveVault(uint256 amount) external {
        token.approve(address(vault), amount);
    }

    function deposit(uint256 amount) external {
        vault.deposit(amount, abi.encode(buyer));
    }

    function transferAndCall(uint256 amount) external {
        token.transferAndCall(address(vault), amount, abi.encode(buyer));
    }
}

contract HostProxy {
    function created(CeloGdAntSeedVault vault, address superToken, address cfa, address sender) external {
        vault.afterAgreementCreated(superToken, cfa, bytes32(0), abi.encode(sender, address(vault)), "", "");
    }

    function updated(CeloGdAntSeedVault vault, address superToken, address cfa, address sender) external {
        vault.afterAgreementUpdated(superToken, cfa, bytes32(0), abi.encode(sender, address(vault)), "", "");
    }

    function terminated(CeloGdAntSeedVault vault, address superToken, address cfa, address sender) external {
        vault.afterAgreementTerminated(superToken, cfa, bytes32(0), abi.encode(sender, address(vault)), "", "");
    }
}

contract FailingToken {
    mapping(address => uint256) public balanceOf;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function approve(address, uint256) external pure returns (bool) {
        return true;
    }

    function transfer(address, uint256) external pure returns (bool) {
        return false;
    }

    function transferFrom(address, address, uint256) external pure returns (bool) {
        return false;
    }
}

contract Outsider {
    CeloGdAntSeedVault public vault;

    constructor(CeloGdAntSeedVault vault_) {
        vault = vault_;
    }

    function transferOwnership(address to) external {
        vault.transferOwnership(to);
    }

    function setSuperfluidConfig(address h, address c) external {
        vault.setSuperfluidConfig(h, c);
    }

    function setStaticOracleConfig(address o, address c, uint256 f) external {
        vault.setStaticOracleConfig(o, c, f);
    }

    function setMinimumUsdThresholds(uint256 a, uint256 b) external {
        vault.setMinimumUsdThresholds(a, b);
    }

    function registerSuperApp(uint256 w) external {
        vault.registerSuperApp(w);
    }

    function sweepToken(address t, address to, uint256 a) external {
        vault.sweepToken(t, to, a);
    }
}

contract CeloGdAntSeedVaultTest {
    Vm constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    MockGdToken token;
    MockCFA cfa;
    MockSuperfluidHost host;
    CeloGdAntSeedVault vault;
    UserProxy user;

    address constant BUYER = address(0xBEEF);

    function setUp() public {
        token = new MockGdToken();
        cfa = new MockCFA();
        host = new MockSuperfluidHost(cfa);
        CeloGdAntSeedVault impl = new CeloGdAntSeedVault(address(token));
        ERC1967Proxy proxy = new ERC1967Proxy(address(impl), abi.encodeCall(CeloGdAntSeedVault.initialize, (address(this), address(host), address(cfa))));
        vault = CeloGdAntSeedVault(address(proxy));
        // Set fallback to 1e18 so 1 G$ wei = 1 USD wei; makes minimum math trivial in basic tests.
        vault.setStaticOracleConfig(address(0), address(0), 1e18);
        user = new UserProxy(token, vault, BUYER);
        token.mint(address(user), 1_000 ether);
    }

    function testClassicDepositTransfersGd() public {
        setUp();
        user.approveVault(100 ether);
        user.deposit(100 ether);
        require(vault.totalDepositedGd(address(user)) == 100 ether, "deposit recorded");
        require(token.balanceOf(address(vault)) == 100 ether, "vault funded");
    }

    function testErc677TransferAndCallSingleTxDeposit() public {
        setUp();
        user.transferAndCall(25 ether);
        require(vault.totalDepositedGd(address(user)) == 25 ether, "erc677 deposit recorded");
        require(token.balanceOf(address(vault)) == 25 ether, "vault funded");
    }

    function testRejectsFirstDepositBelowOneUsdAndAllowsLaterSmallTopUps() public {
        setUp();
        user.approveVault(2 ether);
        (bool ok, bytes memory err) = address(user).call(abi.encodeWithSignature("deposit(uint256)", 0.5 ether));
        require(!ok, "first deposit below minimum rejected");
        require(bytes4(err) == CeloGdAntSeedVault.FirstDepositBelowMinimum.selector, "wrong first deposit error");

        user.deposit(1 ether);

        (ok, err) = address(user).call(abi.encodeWithSignature("deposit(uint256)", 0.09 ether));
        require(!ok, "subsequent deposit below 10% minimum rejected");
        require(bytes4(err) == CeloGdAntSeedVault.DepositBelowMinimum.selector, "wrong subsequent deposit error");

        user.deposit(0.1 ether);
        user.deposit(0.25 ether);
        require(vault.totalDepositedGd(address(user)) == 1.35 ether, "subsequent top ups at or above 10% allowed");
    }

    function testErc677RejectsSubsequentDepositBelowTenPercentMinimum() public {
        setUp();
        user.transferAndCall(1 ether);

        (bool ok, ) = address(user).call(abi.encodeWithSignature("transferAndCall(uint256)", 0.05 ether));
        require(!ok, "erc677 subsequent deposit below 10% minimum rejected");

        user.transferAndCall(0.1 ether);
        require(vault.totalDepositedGd(address(user)) == 1.1 ether, "erc677 subsequent deposit at 10% allowed");
    }

    function testSubsequentDepositTracksUpdatedMinimumThreshold() public {
        setUp();
        user.approveVault(3 ether);
        user.deposit(1 ether);

        vault.setMinimumUsdThresholds(2 ether, 1 ether);

        (bool ok, bytes memory err) = address(user).call(abi.encodeWithSignature("deposit(uint256)", 0.19 ether));
        require(!ok, "subsequent deposit below updated 10% minimum rejected");
        require(bytes4(err) == CeloGdAntSeedVault.DepositBelowMinimum.selector, "wrong updated subsequent deposit error");

        user.deposit(0.2 ether);
        require(vault.totalDepositedGd(address(user)) == 1.2 ether, "subsequent deposit at updated 10% minimum allowed");
    }

    function testSubsequentDepositAboveUint128MaxNotMisquoted() public {
        setUp();
        uint256 largeAmount = uint256(type(uint128).max) + 1;
        token.mint(address(user), largeAmount);
        user.approveVault(1 ether + largeAmount);

        user.deposit(1 ether);
        user.deposit(largeAmount);
        require(vault.totalDepositedGd(address(user)) == 1 ether + largeAmount, "large subsequent deposit allowed");
    }

    function testRegisterSuperAppCallsConfiguredHost() public {
        setUp();
        vault.registerSuperApp(12345);
        require(host.registeredApp() == address(vault), "registered app");
        require(host.registeredConfigWord() == 12345, "config word");
    }

    function testOnlySuperfluidHostCanCallCallbacks() public {
        setUp();
        (bool ok, ) = address(vault).call(
            abi.encodeWithSignature(
                "afterAgreementCreated(address,address,bytes32,bytes,bytes,bytes)",
                address(token),
                address(cfa),
                bytes32(0),
                abi.encode(address(user), address(vault)),
                "",
                ""
            )
        );
        require(!ok, "non-host callback rejected");
    }

    function testSuperAppCreateUpdateTerminateStreamLifecycleAndPreservesCtx() public {
        setUp();
        // ctx is treated as userData by MockSuperfluidHost.decodeCtx; pass abi.encode(buyer) so vault can decode it.
        bytes memory ctx = abi.encode(BUYER);
        int96 flowRate = 38580246913580; // ~100 G$ / 30 days at 18 decimals
        bytes memory returnedCtx = host.createFlow(vault, address(token), address(user), flowRate, ctx);
        require(keccak256(returnedCtx) == keccak256(ctx), "create ctx preserved");
        require(vault.streamBuyer(address(user)) == BUYER, "buyer recorded");

        int96 updatedFlowRate = flowRate * 2;
        returnedCtx = host.updateFlow(vault, address(token), address(user), updatedFlowRate, ctx);
        require(keccak256(returnedCtx) == keccak256(ctx), "update ctx preserved");
        require(vault.streamBuyer(address(user)) == BUYER, "buyer preserved on update");

        returnedCtx = host.terminateFlow(vault, address(token), address(user), ctx);
        require(keccak256(returnedCtx) == keccak256(ctx), "termination ctx preserved");
    }

    function testSuperAppRejectsWrongTokenAgreementReceiverAndNegativeFlow() public {
        setUp();
        MockGdToken wrongToken = new MockGdToken();
        (bool ok, ) = address(host).call(
            abi.encodeWithSignature("createFlow(address,address,address,int96,bytes)", address(vault), address(wrongToken), address(user), int96(1), "")
        );
        require(!ok, "wrong token rejected");

        MockCFA otherCfa = new MockCFA();
        vault.setSuperfluidConfig(address(host), address(otherCfa));
        (ok, ) = address(host).call(
            abi.encodeWithSignature("createFlow(address,address,address,int96,bytes)", address(vault), address(token), address(user), int96(1), "")
        );
        require(!ok, "wrong agreement rejected");

        vault.setSuperfluidConfig(address(host), address(cfa));
        (ok, ) = address(host).call(
            abi.encodeWithSignature(
                "createFlowWrongReceiver(address,address,address,address,int96)",
                address(vault),
                address(token),
                address(user),
                address(0xBEEF),
                int96(1)
            )
        );
        require(!ok, "wrong receiver rejected");

        (ok, ) = address(host).call(
            abi.encodeWithSignature("createFlow(address,address,address,int96,bytes)", address(vault), address(token), address(user), int96(-1), "")
        );
        require(!ok, "negative flow rejected");
    }

    function testRejectsMonthlyStreamBelowOneUsd() public {
        setUp();
        (bool ok, ) = address(host).call(
            abi.encodeWithSignature("createFlow(address,address,address,int96,bytes)", address(vault), address(token), address(user), int96(1), "")
        );
        require(!ok, "monthly stream below minimum rejected");
    }

    function testUsesStaticOracleForFirstDepositThreshold() public {
        setUp();
        MockStaticOracle oracle = new MockStaticOracle();
        oracle.setQuoteResult(5e17); // 0.5 cUSD per G$
        vault.setStaticOracleConfig(address(oracle), address(0xCCCC), 0);

        user.approveVault(2 ether);
        (bool ok, ) = address(user).call(abi.encodeWithSignature("deposit(uint256)", 1.5 ether));
        require(!ok, "first deposit below $1 reserve equivalent rejected");

        user.deposit(2 ether);
        require(vault.totalDepositedGd(address(user)) == 2 ether, "deposit at oracle-derived threshold succeeds");
    }

    function testUsesStaticOracleForStreamMinimum() public {
        setUp();
        MockStaticOracle oracle = new MockStaticOracle();
        oracle.setQuoteResult(2e17); // 0.2 cUSD per G$
        vault.setStaticOracleConfig(address(oracle), address(0xCCCC), 0);
        uint256 monthSeconds = uint256(30 days);

        uint256 lowFlowValue = uint256(4 ether) / monthSeconds;
        int96 lowFlow = int96(int256(lowFlowValue));
        (bool ok, ) = address(host).call(
            abi.encodeWithSignature("createFlow(address,address,address,int96,bytes)", address(vault), address(token), address(user), lowFlow, "")
        );
        require(!ok, "stream below $1 reserve equivalent rejected");

        uint256 minFlowValue = (uint256(5 ether) + monthSeconds - 1) / monthSeconds;
        int96 minFlow = int96(int256(minFlowValue));
        bytes memory buyerCtx = abi.encode(BUYER);
        bytes memory returnedCtx = host.createFlow(vault, address(token), address(user), minFlow, buyerCtx);
        require(keccak256(returnedCtx) == keccak256(buyerCtx), "ctx passthrough");
    }

    function testAcceptsHighStaticOraclePriceWithoutReasonableBoundsFallback() public {
        setUp();
        MockStaticOracle oracle = new MockStaticOracle();
        oracle.setQuoteResult(2e21); // 2000 cUSD per G$ -> above the old max-reasonable bound path
        vault.setStaticOracleConfig(address(oracle), address(0xCCCC), 0);

        user.approveVault(1 ether);
        user.deposit(0.001 ether);
        require(vault.totalDepositedGd(address(user)) == 0.001 ether, "high reserve price should be used directly");
    }

    function testCannotReinitialize() public {
        setUp();
        (bool ok, ) = address(vault).call(abi.encodeCall(CeloGdAntSeedVault.initialize, (address(this), address(host), address(cfa))));
        require(!ok, "double init rejected");
    }

    function testOnlyOwnerCanUpgrade() public {
        setUp();
        CeloGdAntSeedVault newImpl = new CeloGdAntSeedVault(address(token));
        // owner (address(this)) can call upgradeToAndCall
        vault.upgradeToAndCall(address(newImpl), "");

        // non-owner cannot
        UpgradeHelper outsider = new UpgradeHelper();
        (bool ok, ) = address(outsider).call(abi.encodeWithSignature("upgrade(address,address)", address(vault), address(newImpl)));
        require(!ok, "non-owner upgrade rejected");
    }

    // --- ZeroAmount ---

    function testDepositRejectsZeroAmount() public {
        setUp();
        (bool ok, ) = address(vault).call(abi.encodeWithSignature("deposit(uint256,bytes)", uint256(0), abi.encode(BUYER)));
        require(!ok, "zero amount deposit rejected");
    }

    // --- MissingBuyerAddress ---

    function testDepositRejectsMissingBuyer() public {
        setUp();
        user.approveVault(1 ether);
        (bool ok, ) = address(vault).call(abi.encodeWithSignature("deposit(uint256,bytes)", uint256(1 ether), bytes("")));
        require(!ok, "missing buyer rejected");
    }

    // --- FirstDepositBelowMinimum and MissingBuyerAddress via ERC677 ---

    function testErc677RejectsFirstDepositBelowMinimum() public {
        setUp();
        token.mint(address(this), 1 ether);
        (bool ok, ) = address(token).call(
            abi.encodeWithSignature("transferAndCall(address,uint256,bytes)", address(vault), uint256(0.5 ether), abi.encode(BUYER))
        );
        require(!ok, "erc677 first deposit below minimum rejected");
    }

    function testErc677RejectsMissingBuyer() public {
        setUp();
        token.mint(address(this), 2 ether);
        (bool ok, ) = address(token).call(abi.encodeWithSignature("transferAndCall(address,uint256,bytes)", address(vault), uint256(1 ether), bytes("")));
        require(!ok, "erc677 missing buyer rejected");
    }

    // --- UnsupportedToken: onlyGdToken modifier ---

    function testOnTokenTransferRejectsNonGdToken() public {
        setUp();
        (bool ok, ) = address(vault).call(
            abi.encodeWithSignature("onTokenTransfer(address,uint256,bytes)", address(this), uint256(1 ether), abi.encode(BUYER))
        );
        require(!ok, "non-gd token onTokenTransfer rejected");
    }

    // --- TransferFailed ---

    function testTransferFailedRevertsDeposit() public {
        setUp();
        FailingToken failToken = new FailingToken();
        CeloGdAntSeedVault failImpl = new CeloGdAntSeedVault(address(failToken));
        ERC1967Proxy failProxy = new ERC1967Proxy(
            address(failImpl),
            abi.encodeCall(CeloGdAntSeedVault.initialize, (address(this), address(host), address(cfa)))
        );
        CeloGdAntSeedVault failVault = CeloGdAntSeedVault(address(failProxy));
        failToken.mint(address(this), 1 ether);
        (bool ok, ) = address(failVault).call(abi.encodeWithSignature("deposit(uint256,bytes)", uint256(1 ether), abi.encode(BUYER)));
        require(!ok, "deposit with failing transferFrom reverts");
    }

    // --- InvalidPriceConfig ---

    function testSetStaticOracleConfigRejectsInvalidPriceConfig() public {
        setUp();
        (bool ok, ) = address(vault).call(abi.encodeWithSignature("setStaticOracleConfig(address,address,uint256)", address(0), address(0), uint256(0)));
        require(!ok, "invalid price config rejected");
    }

    // --- NotOwner for all admin functions ---

    function testOnlyOwnerFunctionsRejectNonOwner() public {
        setUp();
        Outsider outsider = new Outsider(vault);

        (bool ok, ) = address(outsider).call(abi.encodeWithSignature("transferOwnership(address)", address(0xDEAD)));
        require(!ok, "non-owner transferOwnership rejected");

        (ok, ) = address(outsider).call(abi.encodeWithSignature("setSuperfluidConfig(address,address)", address(0), address(0)));
        require(!ok, "non-owner setSuperfluidConfig rejected");

        (ok, ) = address(outsider).call(abi.encodeWithSignature("setStaticOracleConfig(address,address,uint256)", address(0xAB), address(0xAB), uint256(0)));
        require(!ok, "non-owner setStaticOracleConfig rejected");

        (ok, ) = address(outsider).call(abi.encodeWithSignature("setMinimumUsdThresholds(uint256,uint256)", uint256(1), uint256(1)));
        require(!ok, "non-owner setMinimumUsdThresholds rejected");

        (ok, ) = address(outsider).call(abi.encodeWithSignature("registerSuperApp(uint256)", uint256(1)));
        require(!ok, "non-owner registerSuperApp rejected");
    }

    // --- ZeroAddress in transferOwnership ---

    function testTransferOwnershipRejectsZeroAddress() public {
        setUp();
        (bool ok, ) = address(vault).call(abi.encodeWithSignature("transferOwnership(address)", address(0)));
        require(!ok, "transferOwnership to zero rejected");
    }

    function testTransferOwnershipWorks() public {
        setUp();
        address newOwner = address(0xA1B2C3);
        vault.transferOwnership(newOwner);
        require(vault.owner() == newOwner, "ownership transferred");
        // former owner can no longer call admin functions
        (bool ok, ) = address(vault).call(abi.encodeWithSignature("setSuperfluidConfig(address,address)", address(host), address(cfa)));
        require(!ok, "former owner admin access revoked");
    }

    // --- ZeroAddress in registerSuperApp when host is address(0) ---

    function testRegisterSuperAppRejectsZeroHost() public {
        setUp();
        vault.setSuperfluidConfig(address(0), address(cfa));
        (bool ok, ) = address(vault).call(abi.encodeWithSignature("registerSuperApp(uint256)", uint256(12345)));
        require(!ok, "registerSuperApp with zero host rejected");
    }

    // --- NotSuperfluidHost for before* callbacks ---

    function testBeforeCallbacksRequireHost() public {
        setUp();
        bytes memory agreementData = abi.encode(address(user), address(vault));

        (bool ok, ) = address(vault).call(
            abi.encodeWithSignature(
                "beforeAgreementCreated(address,address,bytes32,bytes,bytes)",
                address(token),
                address(cfa),
                bytes32(0),
                agreementData,
                bytes("")
            )
        );
        require(!ok, "beforeAgreementCreated non-host rejected");

        (ok, ) = address(vault).call(
            abi.encodeWithSignature(
                "beforeAgreementUpdated(address,address,bytes32,bytes,bytes)",
                address(token),
                address(cfa),
                bytes32(0),
                agreementData,
                bytes("")
            )
        );
        require(!ok, "beforeAgreementUpdated non-host rejected");

        (ok, ) = address(vault).call(
            abi.encodeWithSignature(
                "beforeAgreementTerminated(address,address,bytes32,bytes,bytes)",
                address(token),
                address(cfa),
                bytes32(0),
                agreementData,
                bytes("")
            )
        );
        require(!ok, "beforeAgreementTerminated non-host rejected");
    }

    // --- NotSuperfluidHost for afterAgreementUpdated and afterAgreementTerminated ---

    function testAfterAgreementUpdatedAndTerminatedRequireHost() public {
        setUp();
        bytes memory agreementData = abi.encode(address(user), address(vault));

        (bool ok, ) = address(vault).call(
            abi.encodeWithSignature(
                "afterAgreementUpdated(address,address,bytes32,bytes,bytes,bytes)",
                address(token),
                address(cfa),
                bytes32(0),
                agreementData,
                bytes(""),
                bytes("")
            )
        );
        require(!ok, "afterAgreementUpdated non-host rejected");

        (ok, ) = address(vault).call(
            abi.encodeWithSignature(
                "afterAgreementTerminated(address,address,bytes32,bytes,bytes,bytes)",
                address(token),
                address(cfa),
                bytes32(0),
                agreementData,
                bytes(""),
                bytes("")
            )
        );
        require(!ok, "afterAgreementTerminated non-host rejected");
    }

    // --- setMinimumUsdThresholds happy path ---

    function testSetMinimumUsdThresholds() public {
        setUp();
        vault.setMinimumUsdThresholds(2_000_000, 3_000_000);
        require(vault.minFirstDepositUsd() == 2_000_000, "min deposit threshold updated");
        require(vault.minMonthlyStreamUsd() == 3_000_000, "min stream threshold updated");
    }

    // --- gdUsdPerToken ---

    function testGdUsdPerTokenReturnsFallbackWhenOracleNotSet() public {
        setUp();
        // No oracle configured; should return the fallback set at init.
        require(vault.gdUsdPerToken(1e18) == vault.fallbackGdUsdPerToken(), "returns fallback when no oracle");
    }

    function testGdUsdPerTokenReturnsOraclePrice() public {
        setUp();
        MockStaticOracle oracle = new MockStaticOracle();
        oracle.setQuoteResult(5e17); // 0.5 USD per G$
        oracle.setExpectedPool(vault.DEFAULT_STATIC_ORACLE_POOL());
        vault.setStaticOracleConfig(address(oracle), address(0xCCCC), 0);
        require(vault.gdUsdPerToken(1e18) == 5e17, "returns oracle quote directly for default pinned pool");

        address customPool = address(0x9999);
        vault.setStaticOraclePool(customPool);
        require(vault.staticOraclePool() == customPool, "pinned pool updated");
        oracle.setExpectedPool(customPool);
        require(vault.gdUsdPerToken(1e18) == 5e17, "queries updated pinned pool");

        (bool ok, ) = address(vault).call(abi.encodeWithSignature("setStaticOraclePool(address)", address(0)));
        require(!ok, "zero pool rejected");
    }

    function testGdUsdPerTokenFallsBackWhenOracleReturnsZero() public {
        setUp();
        MockStaticOracle oracle = new MockStaticOracle();
        oracle.setQuoteResult(0); // oracle returns 0
        vault.setStaticOracleConfig(address(oracle), address(0xCCCC), 1_000_000);
        require(vault.gdUsdPerToken(1e18) == (uint256(1e18) * 1e18) / vault.fallbackGdUsdPerToken(), "falls back when oracle returns zero");
    }

    function testGdUsdPerTokenFallsBackWhenOracleReverts() public {
        setUp();
        MockRevertingOracle badOracle = new MockRevertingOracle();
        vault.setStaticOracleConfig(address(badOracle), address(0xCCCC), 999_999);
        require(vault.gdUsdPerToken(1e18) == (uint256(1e18) * 1e18) / vault.fallbackGdUsdPerToken(), "falls back when oracle reverts");
    }

    function testGdUsdPerTokenFallsBackWhenCusdIsZero() public {
        setUp();
        MockStaticOracle oracle = new MockStaticOracle();
        oracle.setQuoteResult(5e17);
        // staticOracleCusd is zero (not configured) — oracle path must be skipped
        vault.setStaticOracleConfig(address(0), address(0), 777_777);
        require(vault.gdUsdPerToken(1e18) == (uint256(1e18) * 1e18) / vault.fallbackGdUsdPerToken(), "falls back when cusd not set");
    }

    // --- depositFrom removed ---

    /// @dev `depositFrom` let the Host pull from any approved account; only `depositFromAction` remains.
    function testDepositFromIsRemoved() public {
        setUp();
        user.approveVault(10 ether);
        (bool ok, ) = address(host).call(
            abi.encodeCall(
                MockSuperfluidHost.forward,
                (address(vault), abi.encodeWithSignature("depositFrom(address,uint256,bytes)", address(user), uint256(10 ether), abi.encode(BUYER)))
            )
        );
        require(!ok, "depositFrom not callable");
        require(token.balanceOf(address(vault)) == 0, "nothing pulled");
    }

    // --- sweepToken ---

    function testSweepTokenRecoversGdSentWithoutCallback() public {
        setUp();
        // Plain transfer: no callback, so the vault holds G$ it never credited.
        token.mint(address(vault), 50 ether);
        address recipient = address(0xCAFE);

        vault.sweepToken(address(token), recipient, 50 ether);

        require(token.balanceOf(recipient) == 50 ether, "recipient received");
        require(token.balanceOf(address(vault)) == 0, "vault emptied");
    }

    function testSweepTokenRecoversUnrelatedToken() public {
        setUp();
        MockGdToken other = new MockGdToken();
        other.mint(address(vault), 7 ether);
        vault.sweepToken(address(other), address(0xCAFE), 7 ether);
        require(other.balanceOf(address(0xCAFE)) == 7 ether, "other token swept");
    }

    function testSweepTokenOnlyOwner() public {
        setUp();
        token.mint(address(vault), 1 ether);
        Outsider outsider = new Outsider(vault);
        (bool ok, ) = address(outsider).call(
            abi.encodeWithSignature("sweepToken(address,address,uint256)", address(token), address(outsider), uint256(1 ether))
        );
        require(!ok, "non-owner sweep rejected");
        require(token.balanceOf(address(vault)) == 1 ether, "funds untouched");
    }

    function testSweepTokenRejectsInvalidArgs() public {
        setUp();
        token.mint(address(vault), 1 ether);

        (bool ok, ) = address(vault).call(abi.encodeWithSignature("sweepToken(address,address,uint256)", address(0), address(0xCAFE), uint256(1)));
        require(!ok, "zero token rejected");

        (ok, ) = address(vault).call(abi.encodeWithSignature("sweepToken(address,address,uint256)", address(token), address(0), uint256(1)));
        require(!ok, "zero recipient rejected");

        (ok, ) = address(vault).call(abi.encodeWithSignature("sweepToken(address,address,uint256)", address(token), address(0xCAFE), uint256(0)));
        require(!ok, "zero amount rejected");

        // An EOA "token" would make the low-level call succeed silently.
        (ok, ) = address(vault).call(abi.encodeWithSignature("sweepToken(address,address,uint256)", address(0xE0A), address(0xCAFE), uint256(1)));
        require(!ok, "non-contract token rejected");
    }

    function testSweepTokenRevertsWhenTransferFails() public {
        setUp();
        FailingToken failToken = new FailingToken();
        (bool ok, ) = address(vault).call(abi.encodeWithSignature("sweepToken(address,address,uint256)", address(failToken), address(0xCAFE), uint256(1)));
        require(!ok, "failed transfer reverts");
    }

    // --- stream termination must never revert (a revert gets the app jailed) ---

    function testTerminationDoesNotRevertWhenBuyerWasNeverRecorded() public {
        setUp();
        // Stream predates `streamBuyer` tracking: no stored buyer for the sender.
        cfa.setFlow(address(user), 0);
        (bool ok, ) = address(host).call(
            abi.encodeWithSignature(
                "callAfterTerminated(address,address,address,bytes)",
                address(vault),
                address(token),
                address(cfa),
                abi.encode(address(user), address(vault))
            )
        );
        require(ok, "termination without stored buyer must not revert");
    }

    function testTerminationDoesNotRevertAfterConfigChange() public {
        setUp();
        host.createFlow(vault, address(token), address(user), 38580246913580, abi.encode(BUYER));

        // Owner re-points the agreement while the stream is still open.
        vault.setSuperfluidConfig(address(host), address(new MockCFA()));
        (bool ok, ) = address(host).call(
            abi.encodeWithSignature("terminateFlow(address,address,address,bytes)", address(vault), address(token), address(user), abi.encode(BUYER))
        );
        require(ok, "termination with changed agreement must not revert");
    }

    function testTerminationDoesNotRevertForWrongTokenOrReceiver() public {
        setUp();
        host.createFlow(vault, address(token), address(user), 38580246913580, abi.encode(BUYER));

        (bool ok, ) = address(host).call(
            abi.encodeWithSignature(
                "callAfterTerminated(address,address,address,bytes)",
                address(vault),
                address(0xBAD),
                address(cfa),
                abi.encode(address(user), address(vault))
            )
        );
        require(ok, "wrong token must not revert");

        (ok, ) = address(host).call(
            abi.encodeWithSignature(
                "callAfterTerminated(address,address,address,bytes)",
                address(vault),
                address(token),
                address(cfa),
                abi.encode(address(user), address(0xBEEF))
            )
        );
        require(ok, "wrong receiver must not revert");
    }

    function testTerminationReportsElapsedFlowUsingBlockTimestamp() public {
        setUp();
        int96 flowRate = 38580246913580;
        uint256 start = block.timestamp;
        host.createFlow(vault, address(token), address(user), flowRate, abi.encode(BUYER));

        vm.warp(start + 1000);
        vm.recordLogs();
        host.terminateFlow(vault, address(token), address(user), abi.encode(BUYER));

        (address buyer_, int96 reportedRate, uint256 monthly, uint256 totalFlow) = _lastStreamUpdated();
        require(buyer_ == BUYER, "terminated stream keeps buyer");
        require(reportedRate == 0, "flow ended");
        require(monthly == 0, "no monthly amount");
        require(totalFlow == uint256(uint96(flowRate)) * 1000, "elapsed flow from block.timestamp");
    }

    function testTerminationIgnoresNonCfaAgreementDataWithoutDecoding() public {
        setUp();
        // Non-CFA agreement data with a dirty first word: decoding it as (address, address) would revert.
        bytes memory foreignData = abi.encode(type(uint256).max, uint256(1), uint256(2));
        vm.recordLogs();
        (bool ok, bytes memory ret) = address(host).call(
            abi.encodeWithSignature(
                "callAfterTerminated(address,address,address,bytes)",
                address(vault),
                address(token),
                address(0xA11CE),
                foreignData
            )
        );
        require(ok, "non-CFA termination must not revert");
        require(keccak256(abi.decode(ret, (bytes))) == keccak256(""), "ctx returned unchanged");
        (address account, bytes4 reason) = _lastTerminationIgnored();
        require(account == address(0), "no sender decoded");
        require(reason == CeloGdAntSeedVault.UnsupportedAgreement.selector, "unsupported agreement reported");
    }

    function testTerminationIgnoresMalformedCfaAgreementData() public {
        setUp();
        bytes[3] memory malformed = [
            bytes(hex"1234"),
            abi.encode(type(uint256).max, address(vault)),
            abi.encode(address(user), type(uint256).max)
        ];
        for (uint256 i = 0; i < malformed.length; i++) {
            vm.recordLogs();
            (bool ok, ) = address(host).call(
                abi.encodeWithSignature(
                    "callAfterTerminated(address,address,address,bytes)",
                    address(vault),
                    address(token),
                    address(cfa),
                    malformed[i]
                )
            );
            require(ok, "malformed agreement data must not revert");
            (, bytes4 reason) = _lastTerminationIgnored();
            require(reason == CeloGdAntSeedVault.InvalidAgreementData.selector, "invalid agreement data reported");
        }
    }

    function testBeforeAgreementTerminatedNeverRevertsOnInvalidInputs() public {
        setUp();
        bytes memory emptySnapshot = abi.encode(uint256(0), int96(0));

        // Wrong token
        bytes memory cbdata = abi.decode(
            host.forward(
                address(vault),
                abi.encodeCall(
                    CeloGdAntSeedVault.beforeAgreementTerminated,
                    (address(0xBAD), address(cfa), bytes32(0), abi.encode(address(user), address(vault)), "")
                )
            ),
            (bytes)
        );
        require(keccak256(cbdata) == keccak256(emptySnapshot), "wrong token returns empty snapshot");

        // Non-CFA agreement class with dirty agreementData
        cbdata = abi.decode(
            host.forward(
                address(vault),
                abi.encodeCall(
                    CeloGdAntSeedVault.beforeAgreementTerminated,
                    (address(token), address(0xA11CE), bytes32(0), abi.encode(type(uint256).max, uint256(1)), "")
                )
            ),
            (bytes)
        );
        require(keccak256(cbdata) == keccak256(emptySnapshot), "non-CFA returns empty snapshot");

        // Malformed CFA agreementData: short, dirty sender, dirty receiver
        bytes[3] memory malformed = [
            bytes(hex"1234"),
            abi.encode(type(uint256).max, address(vault)),
            abi.encode(address(user), type(uint256).max)
        ];
        for (uint256 i = 0; i < malformed.length; i++) {
            cbdata = abi.decode(
                host.forward(
                    address(vault),
                    abi.encodeCall(
                        CeloGdAntSeedVault.beforeAgreementTerminated,
                        (address(token), address(cfa), bytes32(0), malformed[i], "")
                    )
                ),
                (bytes)
            );
            require(keccak256(cbdata) == keccak256(emptySnapshot), "malformed data returns empty snapshot");
        }

        // Wrong receiver
        cbdata = abi.decode(
            host.forward(
                address(vault),
                abi.encodeCall(
                    CeloGdAntSeedVault.beforeAgreementTerminated,
                    (address(token), address(cfa), bytes32(0), abi.encode(address(user), address(0xBEEF)), "")
                )
            ),
            (bytes)
        );
        require(keccak256(cbdata) == keccak256(emptySnapshot), "wrong receiver returns empty snapshot");
    }

    function testTerminationPreservesNonEmptyCtxAndEmitsDiagnosticReasons() public {
        setUp();
        bytes memory ctx = abi.encode(BUYER);

        // Wrong token
        vm.recordLogs();
        bytes memory retCtx = abi.decode(
            host.forward(
                address(vault),
                abi.encodeCall(
                    CeloGdAntSeedVault.afterAgreementTerminated,
                    (address(0xBAD), address(cfa), bytes32(0), abi.encode(address(user), address(vault)), "", ctx)
                )
            ),
            (bytes)
        );
        require(keccak256(retCtx) == keccak256(ctx), "wrong token preserves ctx");
        (address account, bytes4 reason) = _lastTerminationIgnored();
        require(account == address(0), "wrong token does not decode sender");
        require(reason == CeloGdAntSeedVault.UnsupportedToken.selector, "unsupported token reported");

        // Wrong receiver
        vm.recordLogs();
        retCtx = abi.decode(
            host.forward(
                address(vault),
                abi.encodeCall(
                    CeloGdAntSeedVault.afterAgreementTerminated,
                    (address(token), address(cfa), bytes32(0), abi.encode(address(user), address(0xBEEF)), "", ctx)
                )
            ),
            (bytes)
        );
        require(keccak256(retCtx) == keccak256(ctx), "wrong receiver preserves ctx");
        (account, reason) = _lastTerminationIgnored();
        require(account == address(user), "wrong receiver reports sender");
        require(reason == CeloGdAntSeedVault.WrongReceiver.selector, "wrong receiver reported");
    }

    function testTerminationDoesNotRevertWhenCfaNegativeOrOracleReverts() public {
        setUp();
        int96 flowRate = 38580246913580;
        uint256 start = block.timestamp;
        host.createFlow(vault, address(token), address(user), flowRate, abi.encode(BUYER));

        // Even if CFA reports a negative flow rate, the oracle reverts, and the minimum is max,
        // termination must not query them or revert.
        cfa.setFlow(address(user), -1);
        MockRevertingOracle revertingOracle = new MockRevertingOracle();
        vault.setStaticOracleConfig(address(revertingOracle), address(0xC05D), 1e18);
        vault.setMinimumUsdThresholds(type(uint256).max, type(uint256).max);

        vm.warp(start + 500);
        bytes memory ctx = abi.encode(BUYER);
        bytes memory cbdata = abi.encode(start, flowRate);
        vm.recordLogs();
        bytes memory retCtx = abi.decode(
            host.forward(
                address(vault),
                abi.encodeCall(
                    CeloGdAntSeedVault.afterAgreementTerminated,
                    (address(token), address(cfa), bytes32(0), abi.encode(address(user), address(vault)), cbdata, ctx)
                )
            ),
            (bytes)
        );
        require(keccak256(retCtx) == keccak256(ctx), "ctx preserved");
        (address buyer_, int96 reportedRate, uint256 monthly, uint256 totalFlow) = _lastStreamUpdated();
        require(buyer_ == BUYER, "stored buyer kept");
        require(reportedRate == 0, "flow rate is zero");
        require(monthly == 0, "monthly amount is zero");
        require(totalFlow == uint256(uint96(flowRate)) * 500, "elapsed flow recorded");
    }

    /// @dev Fuzzes both termination callbacks with arbitrary inputs from the Host to guarantee they never revert.
    function testFuzzTerminationCallbacksNeverRevert(
        address superToken,
        address agreementClass,
        bytes32 agreementId,
        bytes calldata agreementData,
        bytes calldata ctx
    ) public {
        bytes memory cbdata = abi.decode(
            host.forward(
                address(vault),
                abi.encodeCall(CeloGdAntSeedVault.beforeAgreementTerminated, (superToken, agreementClass, agreementId, agreementData, ctx))
            ),
            (bytes)
        );
        bytes memory retCtx = abi.decode(
            host.forward(
                address(vault),
                abi.encodeCall(CeloGdAntSeedVault.afterAgreementTerminated, (superToken, agreementClass, agreementId, agreementData, cbdata, ctx))
            ),
            (bytes)
        );
        require(keccak256(retCtx) == keccak256(ctx), "termination must return ctx unchanged");
    }

    /// @dev Fuzzes the accepted termination path with a stored buyer, valid positive rate, and varying elapsed time.
    function testFuzzAcceptedTerminationNeverRevertsAndRecordsElapsedFlow(
        uint96 rawFlowRate,
        uint64 elapsedSeconds,
        bytes calldata ctx
    ) public {
        // Bound to positive flow rates that pass createFlow's minimum (1 USD/mo) without overflowing uint128(monthly) * 1e18.
        int96 flowRate = int96(385_802_469_136 + (rawFlowRate % (131_000_000_000_000 - 385_802_469_136 + 1)));
        host.createFlow(vault, address(token), address(user), flowRate, abi.encode(BUYER));

        vm.warp(block.timestamp + uint256(elapsedSeconds));
        vm.recordLogs();
        bytes memory retCtx = host.terminateFlow(vault, address(token), address(user), ctx);

        require(keccak256(retCtx) == keccak256(ctx), "accepted termination must return ctx unchanged");
        (address buyer_, int96 reportedRate, uint256 monthly, uint256 totalFlow) = _lastStreamUpdated();
        require(buyer_ == BUYER, "stored buyer preserved");
        require(reportedRate == 0, "terminated flow rate is zero");
        require(monthly == 0, "terminated monthly amount is zero");
        require(totalFlow == uint256(uint96(flowRate)) * uint256(elapsedSeconds), "elapsed flow matches");
    }

    function testTerminationDoesNotRevertWhenCfaGetFlowRevertsOrCbdataMalformed() public {
        setUp();
        int96 flowRate = 38580246913580;
        host.createFlow(vault, address(token), address(user), flowRate, abi.encode(BUYER));

        // 1. CFA getFlow reverts during beforeAgreementTerminated: falls back to empty snapshot without reverting.
        cfa.setRevertGetFlow(true);
        bytes memory agreementData = abi.encode(address(user), address(vault));
        bytes memory ctx = abi.encode(BUYER);
        bytes memory cbdata = abi.decode(
            host.forward(
                address(vault),
                abi.encodeCall(CeloGdAntSeedVault.beforeAgreementTerminated, (address(token), address(cfa), bytes32(0), agreementData, ctx))
            ),
            (bytes)
        );
        require(keccak256(cbdata) == keccak256(abi.encode(uint256(0), int96(0))), "reverting CFA falls back to empty snapshot");

        vm.recordLogs();
        bytes memory retCtx = abi.decode(
            host.forward(
                address(vault),
                abi.encodeCall(CeloGdAntSeedVault.afterAgreementTerminated, (address(token), address(cfa), bytes32(0), agreementData, cbdata, ctx))
            ),
            (bytes)
        );
        require(keccak256(retCtx) == keccak256(ctx), "ctx preserved when CFA reverts");
        (address buyer_, int96 reportedRate, uint256 monthly, uint256 totalFlow) = _lastStreamUpdated();
        require(buyer_ == BUYER, "stored buyer kept");
        require(reportedRate == 0 && monthly == 0 && totalFlow == 0, "fallback snapshot emits zero elapsed flow");

        // 2. Malformed 64-byte cbdata with dirty int96 upper bits must not revert in afterAgreementTerminated.
        bytes memory dirtyCbdata = abi.encode(block.timestamp, (uint256(1) << 200) | uint256(uint96(flowRate)));
        vm.recordLogs();
        retCtx = abi.decode(
            host.forward(
                address(vault),
                abi.encodeCall(CeloGdAntSeedVault.afterAgreementTerminated, (address(token), address(cfa), bytes32(0), agreementData, dirtyCbdata, ctx))
            ),
            (bytes)
        );
        require(keccak256(retCtx) == keccak256(ctx), "ctx preserved on dirty cbdata");
        (buyer_, reportedRate, monthly, totalFlow) = _lastStreamUpdated();
        require(buyer_ == BUYER && reportedRate == 0 && monthly == 0 && totalFlow == 0, "dirty cbdata falls back to zero flow");
    }

    function testTerminationWithoutStoredBuyerEmitsDiagnostic() public {
        setUp();
        cfa.setFlow(address(user), 0);
        vm.recordLogs();
        host.callAfterTerminated(vault, address(token), address(cfa), abi.encode(address(user), address(vault)));
        (address account, bytes4 reason) = _lastTerminationIgnored();
        require(account == address(user), "sender reported");
        require(reason == CeloGdAntSeedVault.MissingBuyerAddress.selector, "missing buyer reported");
    }

    function testCreateRejectsDirtyPaddedBuyerWithMissingBuyerAddress() public {
        setUp();
        // Valid address in the low 20 bytes, non-zero upper 12 bytes: the backend treats this as no buyer too.
        bytes memory dirtyBuyer = abi.encode((uint256(1) << 200) | uint256(uint160(BUYER)));
        (bool ok, bytes memory err) = address(host).call(
            abi.encodeWithSignature(
                "createFlow(address,address,address,int96,bytes)",
                address(vault),
                address(token),
                address(user),
                int96(38580246913580),
                dirtyBuyer
            )
        );
        require(!ok, "dirty buyer rejected");
        require(bytes4(err) == CeloGdAntSeedVault.MissingBuyerAddress.selector, "rejected as missing buyer");
    }

    function testDepositRejectsDirtyPaddedBuyerWithMissingBuyerAddress() public {
        setUp();
        user.approveVault(1 ether);
        bytes memory dirtyBuyer = abi.encode((uint256(1) << 200) | uint256(uint160(BUYER)));
        (bool ok, bytes memory err) = address(vault).call(abi.encodeWithSignature("deposit(uint256,bytes)", uint256(1 ether), dirtyBuyer));
        require(!ok, "dirty buyer rejected");
        require(bytes4(err) == CeloGdAntSeedVault.MissingBuyerAddress.selector, "rejected as missing buyer");
    }

    /// @dev Decodes the most recent StreamTerminationIgnored log emitted by the vault.
    function _lastTerminationIgnored() internal returns (address account, bytes4 reason) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 sig = keccak256("StreamTerminationIgnored(address,address,address,bytes4)");
        for (uint256 i = logs.length; i > 0; i--) {
            Vm.Log memory l = logs[i - 1];
            if (l.emitter == address(vault) && l.topics[0] == sig) {
                return (address(uint160(uint256(l.topics[1]))), abi.decode(l.data, (bytes4)));
            }
        }
        revert("StreamTerminationIgnored not found");
    }

    // --- update uses the stored buyer ---

    function testUpdateIgnoresUserDataAndKeepsStoredBuyer() public {
        setUp();
        host.createFlow(vault, address(token), address(user), 38580246913580, abi.encode(BUYER));

        vm.recordLogs();
        host.updateFlow(vault, address(token), address(user), 77160493827160, abi.encode(address(0xFEED)));

        (address buyer_, , , ) = _lastStreamUpdated();
        require(buyer_ == BUYER, "update credits stored buyer");
        require(vault.streamBuyer(address(user)) == BUYER, "stored buyer unchanged");
    }

    function testUpdateWithoutStoredBuyerReverts() public {
        setUp();
        cfa.setFlow(address(user), 0);
        (bool ok, ) = address(host).call(
            abi.encodeWithSignature(
                "updateFlow(address,address,address,int96,bytes)",
                address(vault),
                address(token),
                address(user),
                int96(38580246913580),
                abi.encode(BUYER)
            )
        );
        require(!ok, "update without a recorded buyer rejected");
    }

    /// @dev Decodes the most recent StreamUpdated log emitted by the vault.
    function _lastStreamUpdated() internal returns (address buyer_, int96 flowRate, uint256 monthly, uint256 totalFlow) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 sig = keccak256("StreamUpdated(address,address,int96,uint256,uint256)");
        for (uint256 i = logs.length; i > 0; i--) {
            Vm.Log memory l = logs[i - 1];
            if (l.emitter == address(vault) && l.topics[0] == sig) {
                buyer_ = address(uint160(uint256(l.topics[2])));
                (flowRate, monthly, totalFlow) = abi.decode(l.data, (int96, uint256, uint256));
                return (buyer_, flowRate, monthly, totalFlow);
            }
        }
        revert("StreamUpdated not found");
    }

    function testDepositFromActionViaCallAppAction() public {
        setUp();
        user.approveVault(40 ether);

        (bool ok, bytes memory retData) = address(host).call(
            abi.encodeWithSignature("callDepositFromAction(address,address,uint256,bytes)", address(vault), address(user), uint256(40 ether), abi.encode(BUYER))
        );
        require(ok, "depositFromAction via host succeeded");
        bytes memory returnedCtx = abi.decode(retData, (bytes));
        require(returnedCtx.length > 0, "returns ctx");
        require(vault.totalDepositedGd(address(user)) == 40 ether, "deposit recorded under ctx.msgSender");
        require(token.balanceOf(address(vault)) == 40 ether, "vault holds transferred tokens");
    }

    function testDepositFromActionRejectsNonHost() public {
        setUp();
        user.approveVault(10 ether);
        (bool ok, ) = address(vault).call(
            abi.encodeWithSignature("depositFromAction(uint256,bytes,bytes)", uint256(10 ether), abi.encode(BUYER), abi.encode(address(user), bytes("")))
        );
        require(!ok, "non-host depositFromAction rejected");
    }

    function testDepositFromActionRejectsZeroMsgSender() public {
        setUp();
        user.approveVault(10 ether);
        (bool ok, ) = address(host).call(
            abi.encodeWithSignature("callDepositFromAction(address,address,uint256,bytes)", address(vault), address(0), uint256(10 ether), abi.encode(BUYER))
        );
        require(!ok, "zero msgSender depositFromAction rejected");
    }
}

contract UpgradeHelper {
    function upgrade(address vault, address newImpl) external {
        CeloGdAntSeedVault(vault).upgradeToAndCall(newImpl, "");
    }
}
