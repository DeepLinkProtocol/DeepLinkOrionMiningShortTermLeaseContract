#!/usr/bin/env node
// RentDBC: 换 priceSetter（旧 0xf050e9C7 私钥 2026-12-19 泄露）+ 开单次推价偏离熔断。owner 签名。
// 用法: PREFLIGHT_ONLY=1 NEW_PRICE_SETTER=0x... node scripts/rentdbc_rotate_price_setter.mjs
//       NEW_PRICE_SETTER=0x... node scripts/rentdbc_rotate_price_setter.mjs
import { ethers } from 'ethers'
import fs from 'fs'
import dotenv from 'dotenv'

const CENTRAL_ENV = 'C:/Project/Fengxia/deeplink2/project-secret-files-2026-06-12/DeepLinkOrionMiningShortTermLeaseContract/.env'
dotenv.config({ path: CENTRAL_ENV, quiet: true })
const RENTDBC = '0xf49d75b796d12609a40e7e5e47f4ceb37619e321'
const LEAKED = '0xf050e9c7425a9f6f7496f5dd287f9a3575751fc6'
const NEW_PRICE_SETTER = process.env.NEW_PRICE_SETTER || ''
const DEVIATION_X = BigInt(process.env.DEVIATION_X || '10')
const PREFLIGHT_ONLY = process.env.PREFLIGHT_ONLY === '1'
if (!process.env.OWNER_KEY) { console.error('FATAL: OWNER_KEY'); process.exit(1) }
if (!ethers.isAddress(NEW_PRICE_SETTER) || NEW_PRICE_SETTER.toLowerCase() === LEAKED || /^0x0{40}$/i.test(NEW_PRICE_SETTER)) { console.error('FATAL: NEW_PRICE_SETTER'); process.exit(1) }

const provider = new ethers.JsonRpcProvider('https://rpc2.dbcwallet.io', { chainId: 19880818, name: 'dbc' }, { staticNetwork: true })
const k = process.env.OWNER_KEY.startsWith('0x') ? process.env.OWNER_KEY : '0x' + process.env.OWNER_KEY
const wallet = new ethers.Wallet(k, provider)
const c = new ethers.Contract(RENTDBC, [
  'function owner() view returns(address)', 'function priceSetter() view returns(address)',
  'function priceMaxDeviationX() view returns(uint256)', 'function tokenPriceInfo() view returns(uint256,uint256)',
  'function setPriceSetter(address)', 'function setPriceMaxDeviationX(uint256)', 'function version() view returns(uint256)',
], wallet)
const legacy = async () => ({ type: 0, gasPrice: (await provider.getFeeData()).gasPrice, gasLimit: 1000000n })

const owner = await c.owner()
const before = { owner, version: (await c.version()).toString(), priceSetter: await c.priceSetter(), dev: (await c.priceMaxDeviationX()).toString(), price: (await c.tokenPriceInfo())[0].toString() }
console.log('before', before)
if (owner.toLowerCase() !== wallet.address.toLowerCase()) throw new Error('not owner')
if (PREFLIGHT_ONLY) process.exit(0)
let tx = await c.setPriceSetter(NEW_PRICE_SETTER, await legacy()); console.log('setPriceSetter', tx.hash); await tx.wait()
tx = await c.setPriceMaxDeviationX(DEVIATION_X, await legacy()); console.log('setPriceMaxDeviationX', tx.hash); await tx.wait()
const after = { priceSetter: await c.priceSetter(), dev: (await c.priceMaxDeviationX()).toString() }
console.log('after', after)
if (after.priceSetter.toLowerCase() !== NEW_PRICE_SETTER.toLowerCase() || after.dev !== DEVIATION_X.toString()) throw new Error('verify failed')
console.log('✅ RentDBC priceSetter rotated')
