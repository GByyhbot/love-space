'use strict';

/**
 * 最小云函数：验证小程序 → 云函数链路。
 * 注意：不要把 event / context / process.env 原样返回（可能含平台信息）。
 */
const cloud = require('wx-server-sdk');

cloud.init({ env: cloud.DYNAMIC_CURRENT_ENV });

exports.main = async (event) => {
  const wxContext = cloud.getWXContext();
  const name = event && typeof event.name === 'string' ? event.name : 'world';
  return {
    ok: true,
    message: 'hello ' + name + ' from cloud function',
    openid: wxContext.OPENID,
    appid: wxContext.APPID,
    env: wxContext.ENV
  };
};
