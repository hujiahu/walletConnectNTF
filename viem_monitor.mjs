/**
 * NFTMarket 上架 / 买卖事件监听脚本
 * ------------------------------------------------------------
 * 基于 viem（官方文档：https://viem.sh/docs/contract/watchContractEvent）
 * 对应合约：同目录 NFTMarket.sol
 *
 * 监听事件：
 *   - NFTListed          上架（list() 触发）
 *   - NFTSold            成交（buyNFT() 或 tokensReceived() 触发）
 *   - NFTListingCancelled 下架（cancelListing() 触发，辅助）
 *
 * ---------- 使用步骤 ----------
 * 1. 安装依赖（在本文件所在目录执行）：
 *      npm init -y
 *      npm i viem
 *
 * 2. 设置环境变量并启动：
 *    Windows PowerShell:
 *      $env:MARKET_ADDRESS="0x你的NFTMarket合约地址"
 *      $env:RPC_URL="http://127.0.0.1:8545"
 *      node viem_monitor.mjs
 *    Windows CMD:
 *      set MARKET_ADDRESS=0x你的NFTMarket合约地址 && set RPC_URL=http://127.0.0.1:8545 && node viem_monitor.mjs
 *    Linux / macOS:
 *      MARKET_ADDRESS=0x你的NFTMarket合约地址 RPC_URL=http://127.0.0.1:8545 node viem_monitor.mjs
 *
 * 3. 后台常驻运行（链上发生上架/买卖时自动打印日志）：
 *    Windows PowerShell:
 *      Start-Process node -ArgumentList "viem_monitor.mjs" -RedirectStandardOutput "market_monitor.log" -RedirectStandardError "market_monitor.err.log" -WindowStyle Hidden
 *    Linux / macOS:
 *      nohup node viem_monitor.mjs > market_monitor.log 2>&1 &
 *
 * 4. 可选环境变量：
 *      RPC_URL          RPC 节点地址，默认 http://127.0.0.1:8545（Anvil）
 *      MARKET_ADDRESS   NFTMarket 合约地址（必填）
 *      FROM_BLOCK       从该区块开始回放历史日志，例如 0 或 12345
 *      POLL_INTERVAL    轮询间隔（毫秒），默认 2000
 *      TOKEN_DECIMALS   支付 Token 精度，默认 18（仅用于可读价格展示）
 *      EVENT_SET        事件集：course（默认，对应 NFTMarket.sol）| basic（Listed/Purchased）
 */

import { createPublicClient, http, parseAbi, formatUnits } from 'viem';

// --------------------------- 配置 ---------------------------
const RPC_URL = process.env.RPC_URL || 'http://127.0.0.1:8545';
const MARKET_ADDRESS = process.env.MARKET_ADDRESS;
const POLL_INTERVAL = Number(process.env.POLL_INTERVAL || 2000);
const TOKEN_DECIMALS = Number(process.env.TOKEN_DECIMALS ?? 18);
const EVENT_SET = (process.env.EVENT_SET || 'course').toLowerCase();
const FROM_BLOCK = process.env.FROM_BLOCK ? BigInt(process.env.FROM_BLOCK) : undefined;

// 与 NFTMarket.sol 中的事件声明逐字一致
const COURSE_ABI = parseAbi([
  'event NFTListed(uint256 indexed listId, address indexed seller, address indexed nftContractAddr, uint256 tokenId, uint256 price)',
  'event NFTSold(uint256 indexed listId, address indexed seller, address indexed buyer, address nftContractAddr, uint256 tokenId, uint256 price)',
  'event NFTListingCancelled(uint256 indexed listId)'
]);

// 兼容简化版 NFTMarket（Listed / Purchased）
const BASIC_ABI = parseAbi([
  'event Listed(address indexed nft, uint256 indexed tokenId, address seller, uint256 price, address paymentToken)',
  'event Purchased(address indexed nft, uint256 indexed tokenId, address buyer, address seller, uint256 price, address paymentToken)'
]);

const abi = EVENT_SET === 'basic' ? BASIC_ABI : COURSE_ABI;

if (!MARKET_ADDRESS) {
  console.error('[错误] 请先设置 MARKET_ADDRESS 环境变量，例如：');
  console.error('  PowerShell: $env:MARKET_ADDRESS="0x..." ; node viem_monitor.mjs');
  console.error('  Bash:       MARKET_ADDRESS=0x... node viem_monitor.mjs');
  process.exit(1);
}

// 自定义链配置，适配 Anvil / Hardhat / 任意 EVM RPC
const chain = {
  id: Number(process.env.CHAIN_ID || 31337),
  name: process.env.CHAIN_NAME || 'EVM Local / Custom',
  nativeCurrency: { name: 'Ether', symbol: 'ETH', decimals: 18 },
  rpcUrls: { default: { http: [RPC_URL] } }
};

const client = createPublicClient({
  chain,
  transport: http(RPC_URL, { retryCount: 3, retryDelay: 1000 })
});

// --------------------------- 日志格式化 ---------------------------
function formatPrice(price) {
  return `${price.toString()} (${formatUnits(price, TOKEN_DECIMALS)} Token)`;
}

function printLog(log) {
  const time = new Date().toISOString().replace('T', ' ').replace('Z', '');
  const reorgTag = log.removed ? '[链重组回滚] ' : '';
  const header =
    `[${time}] ${reorgTag}${log.eventName}` +
    ` | 区块 #${log.blockNumber}` +
    ` | tx ${log.transactionHash}` +
    ` | logIndex ${log.logIndex}`;

  const a = log.args || {};
  let detail = '';

  switch (log.eventName) {
    case 'NFTListed':
      detail =
        `  [上架] 挂单ID: ${a.listId} | 卖家: ${a.seller}` +
        ` | NFT合约: ${a.nftContractAddr} | TokenID: ${a.tokenId}` +
        ` | 价格: ${formatPrice(a.price)}`;
      break;
    case 'NFTSold':
      detail =
        `  [成交] 挂单ID: ${a.listId} | 卖家: ${a.seller} | 买家: ${a.buyer}` +
        ` | NFT合约: ${a.nftContractAddr} | TokenID: ${a.tokenId}` +
        ` | 价格: ${formatPrice(a.price)}`;
      break;
    case 'NFTListingCancelled':
      detail = `  [下架] 挂单ID: ${a.listId}`;
      break;
    case 'Listed':
      detail =
        `  [上架] NFT合约: ${a.nft} | TokenID: ${a.tokenId}` +
        ` | 卖家: ${a.seller} | 价格: ${formatPrice(a.price)}` +
        ` | 支付代币: ${a.paymentToken}`;
      break;
    case 'Purchased':
      detail =
        `  [成交] NFT合约: ${a.nft} | TokenID: ${a.tokenId}` +
        ` | 买家: ${a.buyer} | 卖家: ${a.seller}` +
        ` | 价格: ${formatPrice(a.price)} | 支付代币: ${a.paymentToken}`;
      break;
    default:
      detail = `  [其他事件] ${JSON.stringify(a, (_, v) => (typeof v === 'bigint' ? v.toString() : v))}`;
  }

  console.log(header);
  console.log(detail);
}

// --------------------------- 主流程 ---------------------------
async function main() {
  console.log('============================================================');
  console.log(' NFTMarket 事件监听器（viem / https://viem.sh）');
  console.log(` RPC_URL       : ${RPC_URL}`);
  console.log(` MARKET_ADDRESS: ${MARKET_ADDRESS}`);
  console.log(` EVENT_SET     : ${EVENT_SET}`);
  console.log(` POLL_INTERVAL : ${POLL_INTERVAL} ms`);
  console.log(' 监听中：等待链上「上架 / 买卖」事件... （按 Ctrl+C 停止）');
  console.log('============================================================');

  // 可选：回放历史日志，避免遗漏启动前已发生的上架/买卖
  if (FROM_BLOCK !== undefined) {
    const toBlock = await client.getBlockNumber();
    console.log(`[历史回放] 区块 ${FROM_BLOCK} ~ ${toBlock} ...`);
    const history = await client.getLogs({
      address: MARKET_ADDRESS,
      abi,
      fromBlock: FROM_BLOCK,
      toBlock,
      strict: true
    });
    history.forEach(printLog);
    console.log(`[历史回放] 完成，共 ${history.length} 条事件日志。`);
  }

  // 实时监听（watchContractEvent：优先 eth_newFilter，不支持时自动降级为 eth_getLogs 轮询）
  const unwatch = client.watchContractEvent({
    address: MARKET_ADDRESS,
    abi,
    pollingInterval: POLL_INTERVAL,
    strict: true,
    onLogs: (logs) => {
      for (const log of logs) printLog(log);
    },
    onError: (err) => {
      console.error(`[监听异常] ${new Date().toISOString()} - ${err.message}`);
    }
  });

  function shutdown(signal) {
    console.log(`\n[${signal}] 收到退出信号，停止监听...`);
    unwatch();
    process.exit(0);
  }

  process.on('SIGINT', () => shutdown('SIGINT'));
  process.on('SIGTERM', () => shutdown('SIGTERM'));
}

main().catch((err) => {
  console.error('[启动失败]', err.message);
  process.exit(1);
});
